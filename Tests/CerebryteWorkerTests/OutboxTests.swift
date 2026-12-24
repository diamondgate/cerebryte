import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// An unavailable coordinator is never a reason to drop a result: it is sent again, unchanged, after `Retry-After`.
@Test(.timeLimit(.minutes(1))) func aResultIsKeptThroughAnOutage() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  let first = try await setup.nextResult()
  first.answer(.refused(CoordinatorProblem(status: 503, reason: "store_unavailable", retryAfterSeconds: 3)))
  try await setup.advanceSleeper(by: .seconds(3))
  let second = try await setup.nextResult()
  #expect(second.request.object == first.request.object)
  second.answer(.unreachable)
  try await setup.advanceSleeper(by: .seconds(1))
  let third = try await setup.nextResult()
  #expect(third.request.object == first.request.object)
  third.answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
}

/// A result whose connection was never made is sent again like one that got no answer, after the same back-off.
@Test(.timeLimit(.minutes(1))) func aResultThatWasNotSentIsSentAgain() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  let first = try await setup.nextResult()
  first.answer(.notSent)
  try await setup.advanceSleeper(by: .seconds(1))
  let second = try await setup.nextResult()
  #expect(second.request.object == first.request.object)
  second.answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
}

/// A result held back for a roster past the bound is sent again, the same bytes, after the same back-off. The retry
/// counts under `roster_stale`: nothing says the coordinator could not be reached.
@Test(.timeLimit(.minutes(1))) func aResultHeldBackIsSentAgain() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  let first = try await setup.nextResult()
  first.answer(.heldBack)
  try await setup.advanceSleeper(by: .seconds(1))
  let second = try await setup.nextResult()
  #expect(second.request.object == first.request.object)
  second.answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
  #expect(engine.metrics.series(MetricCatalog.workerOutboxRetriesTotal) == [["reason": "roster_stale"]: 1])
}

/// A result refused for its signer's request budget is sent again after a back-off, as inside a session, where the
/// refusal carries no `Retry-After`; a quota refusal on the same status is not.
@Test(.timeLimit(.minutes(1))) func aResultRefusedForTheRequestBudgetIsSentAgain() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  let first = try await setup.nextResult()
  first.answer(.refused(CoordinatorProblem(status: 429, reason: "rate_limited")))
  try await setup.advanceSleeper(by: .seconds(1))
  let second = try await setup.nextResult()
  #expect(second.request.object == first.request.object)
  second.answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
  #expect(CoordinatorProblem(status: 429, reason: "rate_limited").isRetryable)
  #expect(!CoordinatorProblem(status: 429, reason: "quota_exceeded").isRetryable)
}

/// A result that expires before an answer is signed again, same body, and the new bytes are kept.
@Test(.timeLimit(.minutes(1))) func anExpiredResultIsSignedAgain() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  let first = try await setup.nextResult()
  first.answer(.unreachable)
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.fleet.clock.advance(by: 600)
  setup.clock.advance(by: .seconds(1))
  let second = try await setup.nextResult()
  #expect(second.request.object != first.request.object)
  #expect(try second.object.header.issuedAt == Fleet.start + 600)
  #expect(
    try StrictJSONBody.decode(ResultBody.self, from: second.object.body)
      == StrictJSONBody.decode(ResultBody.self, from: first.object.body))
  #expect(
    try setup.database.withConnection { try $0.pendingResults() }.map(\.object) == [second.request.object])
  second.answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
}

/// `stale_attempt` or `outcome_not_allowed`: the coordinator has moved on, whether it recorded an earlier copy or
/// fenced the attempt; the worker cannot tell which, so it stops, and says so.
@Test(.timeLimit(.minutes(1)), arguments: ["stale_attempt", "outcome_not_allowed"])
func aResultTheCoordinatorMovedOnFromIsUnconfirmed(reason: String) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(
        reference: offer.reference, status: .stop(.canceled, cancel: try setup.fleet.cancel(offer.jobID)))
    ]))
  try await setup.nextResult().answer(.refused(CoordinatorProblem(status: 409, reason: reason)))
  try await eventually { try setup.attempt(offer.reference)?.phase == .reported }
  #expect(setup.alerts.all == [.resultDeliveryUnconfirmed(jobID: offer.jobID, attempt: 1, reason: reason)])
  #expect(try setup.database.withConnection { try $0.pendingResults() }.isEmpty)
}

/// A node whose grant to report results is withdrawn, or which is itself suspended, keeps its results and tries
/// again with each heartbeat, so they land if it is restored.
@Test(.timeLimit(.minutes(1)), arguments: ["permission_not_granted", "signer_not_active"])
func aResultRefusedForTheNodesStandingIsKept(reason: String) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  let first = try await setup.nextResult()
  first.answer(.refused(CoordinatorProblem(status: 403, reason: reason)))
  #expect(try setup.database.withConnection { try $0.hasPendingResult(for: reference) })
  try await setup.heartbeatRound(engine, reply: try setup.reply())
  let again = try await setup.nextResult()
  #expect(again.request.object == first.request.object)
  again.answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
}

/// Any other refusal is the coordinator's final answer for the result.
@Test(.timeLimit(.minutes(1))) func aResultRefusedOtherwiseIsAnswered() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  try await setup.nextResult().answer(.refused(CoordinatorProblem(status: 400, reason: "invalid_body")))
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
  #expect(setup.log.entries("result_refused").map { $0.metadata["reason"] } == ["invalid_body"])
}

extension EngineSetup {
  /// An offer refused at admission, whose refusal waits in the outbox.
  func refusedOffer(on engine: WorkerEngine) async throws -> AttemptReference {
    let offer = try fleet.offer(try fleet.diagnosticSpec(task: .unsupported(kind: "shell", members: [:])))
    #expect(try await engine.admit(offer) == .refused("unsupported_task"))
    return offer.reference
  }

  func nextResult() async throws -> ScriptedRequest {
    try await transport.next {
      if case .result = $0 { return true }
      return false
    }
  }
}

extension Connection {
  func hasPendingResult(for reference: AttemptReference) throws -> Bool {
    try pendingResults().contains { $0.reference == reference }
  }
}

/// A result refused for its time window points at a clock out of step, the worker's or the coordinator's
/// (cerebryte#23): it is kept and signed again after a slow back-off, and the skew is raised once per episode.
@Test(.timeLimit(.minutes(1)), arguments: ["expired", "not_yet_valid"])
func aResultRefusedForItsTimeIsKeptAndSignedAgain(reason: String) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let reference = try await setup.refusedOffer(on: engine)
  let first = try await setup.nextResult()
  first.answer(.refused(CoordinatorProblem(status: 400, reason: reason)))
  var skew = WorkerLimits.standard.clockSkewBackoff
  try await setup.advanceSleeper(by: skew.next(retryAfterSeconds: nil, random: { 0.5 }) - .seconds(1))
  #expect(!setup.transport.hasPending)
  setup.fleet.clock.advance(by: 30)
  setup.clock.advance(by: .seconds(1))
  let second = try await setup.nextResult()
  #expect(try second.object.header.issuedAt == Fleet.start + 30)
  #expect(
    try StrictJSONBody.decode(ResultBody.self, from: second.object.body)
      == StrictJSONBody.decode(ResultBody.self, from: first.object.body))
  second.answer(.refused(CoordinatorProblem(status: 400, reason: reason)))
  try await setup.advanceSleeper(by: .seconds(3600))
  try await setup.nextResult().answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: reference) } }
  #expect(setup.alerts.all == [.clockSkewSuspected(reason: reason)])
}

/// Heartbeats refused for their time window raise the same alert, once per episode; an answered heartbeat ends
/// the episode.
@Test(.timeLimit(.minutes(1))) func heartbeatsRefusedForTheirTimeRaiseClockSkewOncePerEpisode() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  for answer in [
    CoordinatorAnswer.refused(CoordinatorProblem(status: 400, reason: "not_yet_valid")),
    .refused(CoordinatorProblem(status: 400, reason: "expired")),
    .heartbeat(try setup.reply()),
    .refused(CoordinatorProblem(status: 400, reason: "expired")),
  ] {
    let round = Task { try await engine.heartbeat() }
    try await setup.transport.nextHeartbeat().answer(answer)
    try await value(of: round)
  }
  #expect(
    setup.alerts.all == [
      .clockSkewSuspected(reason: "not_yet_valid"), .clockSkewSuspected(reason: "expired"),
    ])
}

/// The worker's own sweep prunes results the configured retention, by default 24 hours, after the coordinator
/// answered them; results still waiting are never pruned, however old.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [WorkerLimits.standard, try WorkerLimits(answeredResultRetentionSeconds: 3_600)])
func answeredResultsArePrunedAfterTheirRetention(limits: WorkerLimits) async throws {
  let setup = try EngineSetup(limits: limits)
  let engine = try await setup.readyEngine()
  let answered = try await setup.refusedOffer(on: engine)
  try await setup.nextResult().answer(.accepted)
  try await eventually { try setup.database.withConnection { try !$0.hasPendingResult(for: answered) } }
  let waiting = try await setup.refusedOffer(on: engine)
  _ = try await setup.nextResult()
  let stored = {
    try setup.database.withConnection { connection in
      try [answered, waiting].filter { try connection.hasResult(for: $0) }
    }
  }
  setup.fleet.clock.advance(by: TimeInterval(limits.answeredResultRetentionSeconds))
  await engine.watch()
  #expect(try stored() == [answered, waiting])
  setup.fleet.clock.advance(by: 1)
  await engine.watch()
  #expect(try stored() == [waiting])
}

/// The refusal sent for an attempt fenced before it was told started is expected to find the coordinator moved
/// on: that is not raised.
@Test(.timeLimit(.minutes(1)), arguments: [StopReason.superseded, .notAssignedToNode, .unknownAttempt])
func aRefusalForAFencedAttemptIsNotRaisedWhenTheCoordinatorMovedOn(reason: StopReason) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.startRequested(on: engine)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(reason, cancel: nil))
    ]))
  try await setup.nextResult().answer(.refused(CoordinatorProblem(status: 409, reason: "stale_attempt")))
  try await eventually { try setup.attempt(offer.reference)?.phase == .reported }
  #expect(setup.alerts.all.isEmpty)
}
