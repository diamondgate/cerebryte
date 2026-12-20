import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// `started` for an attempt whose start had no answer runs it; `withdrawn` drops one never run.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aReplyStartsOrWithdrawsAnAttemptAskedToStart() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let started = try await setup.startRequested(on: engine)
  let withdrawn = try await setup.startRequested(on: engine)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: started.reference, status: .started),
      AttemptAnswer(reference: withdrawn.reference, status: .withdrawn),
    ]))
  try await eventually { try setup.attempt(started.reference)?.phase == .executing }
  #expect(try setup.attempt(withdrawn.reference)?.phase == .dropped)
  #expect(try setup.events().contains { $0.event == .dropped && $0.reason == "withdrawn" })
  #expect(try setup.database.withConnection { try $0.pendingResults() }.isEmpty)
}

/// Any stop for an attempt never told started is answered `refused`, whatever its cancel says.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [StopReason.cancelled, .jobExpired, .superseded])
func aStopForAnAttemptNeverStartedIsRefused(reason: StopReason) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.startRequested(on: engine)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(reason, cancel: Data([1, 2, 3])))
    ]))
  #expect(try setup.attempt(offer.reference)?.phase == .refusing)
  let results = try setup.database.withConnection { try $0.pendingResults() }
  #expect(results.map(\.outcome) == [.refused])
  #expect(results.map(\.reason) == [reason.rawValue])
}

/// A verified cancel from the job's own submitter stops the run, which reports `cancelled`; its content hash is
/// kept with that attempt only.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aVerifiedCancelStopsTheRun() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  let cancel = try setup.fleet.cancel(offer.jobID)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(.cancelled, cancel: cancel))
    ]))
  let result = try await setup.transport.next()
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(body.outcome == .cancelled)
  #expect(try setup.attempt(offer.reference)?.cancelHash == SignedObject(parsing: cancel).contentHash)
  #expect(try setup.attempt(offer.reference)?.phase == .finished)
}

/// A cancel signed by another identity than the submitter is not obeyed: the run goes on, and the refusal is
/// raised once however often it is relayed.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCancelFromAnotherIdentityIsNotObeyed() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  let foreign = try setup.fleet.cancel(offer.jobID, by: Fleet.agent)
  for _ in 1...2 {
    try await setup.heartbeatRound(
      engine,
      reply: try setup.reply(attempts: [
        AttemptAnswer(reference: offer.reference, status: .stop(.cancelled, cancel: foreign))
      ]))
  }
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
  #expect(try setup.attempt(offer.reference)?.cancelHash == nil)
  #expect(setup.alerts.all == [.cancelRefused(jobID: offer.jobID, attempt: 1, reason: "not_own")])
  #expect(try setup.events().filter { $0.event == .cancelRefused }.count == 1)
}

/// The cancel obeyed for attempt 1 is not a cancel for attempt 2: relayed for it, it is a replay, never obeyed.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCancelObeyedForOneAttemptIsNotTakenForAnother() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let spec = try setup.fleet.diagnosticSpec(runSeconds: 1_000, maxRuntimeSeconds: 2_000)
  let first = try setup.fleet.offer(spec, attempt: 1)
  try await setup.started(first, on: engine)
  let cancel = try setup.fleet.cancel(first.jobID)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: first.reference, status: .stop(.cancelled, cancel: cancel))
    ]))
  try await setup.transport.next().answer(.accepted)
  try await eventually { try setup.attempt(first.reference)?.phase == .reported }

  let second = try setup.fleet.offer(spec, attempt: 2)
  try await setup.started(second, on: engine)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: second.reference, status: .stop(.cancelled, cancel: cancel))
    ]))
  #expect(try setup.attempt(second.reference)?.phase == .executing)
  #expect(try setup.attempt(second.reference)?.cancelHash == nil)
  #expect(setup.alerts.all == [.cancelRefused(jobID: second.jobID, attempt: 2, reason: "replayed")])
}

/// Two exchanges checking the same cancel at once: the one that finds it already obeyed for this attempt takes it
/// as obeyed, not as a replay to raise.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCancelObeyedMeanwhileIsNotRaisedAsRefused() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  let before = try #require(try setup.attempt(offer.reference))
  let cancel = try setup.fleet.cancel(offer.jobID)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(.cancelled, cancel: cancel))
    ]))
  // The other exchange read the attempt before the cancel was kept.
  #expect(try await engine.obey(cancel, for: before))
  #expect(setup.alerts.all.isEmpty)
}

/// A coordinator relaying cancels that fail cannot flood the alerts: every refusal is counted and logged, but
/// each attempt raises and records one at most once per interval; the count ends with the attempt.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [WorkerAlertThresholds.standard, try shortCancelInterval()])
func refusedCancelsAreRaisedOncePerAttemptPerInterval(thresholds: WorkerAlertThresholds) async throws {
  let setup = try EngineSetup(alertThresholds: thresholds)
  let engine = try await setup.readyEngine()
  // Runs longer than the interval, so moving the worker's clock does not end it.
  let offer = try await setup.running(on: engine, runSeconds: 50_000)
  let interval = thresholds.cancelRefusedAlertIntervalSeconds
  let relay = { (cancel: Data) in
    try await setup.heartbeatRound(
      engine,
      reply: try setup.reply(attempts: [
        AttemptAnswer(reference: offer.reference, status: .stop(.cancelled, cancel: cancel))
      ]))
  }
  for byte in UInt8(1)...3 { try await relay(Data([byte])) }
  // The interval is timed on the worker's own clock: a wall clock stepping a day changes nothing.
  setup.fleet.clock.advance(by: 86_400)
  setup.clock.advance(by: .seconds(interval - 1))
  try await relay(Data([4]))
  #expect(setup.alerts.all.count == 1)
  setup.clock.advance(by: .seconds(1))
  try await relay(Data([5]))
  #expect(setup.alerts.all.count == 2)
  #expect(try setup.events().filter { $0.event == .cancelRefused }.count == 2)
  #expect(setup.log.entries("cancel_refused").map { $0.metadata["refusals"] } == ["1", "2", "3", "4", "5"])
  #expect(await engine.cancelRefusals[offer.reference] != nil)
  try await setup.fence(offer, on: engine)
  #expect(await engine.cancelRefusals.isEmpty)
}

func shortCancelInterval() throws -> WorkerAlertThresholds {
  try WorkerAlertThresholds(cancelRefusedAlertIntervalSeconds: 600)
}

/// Fencing stops end the run with no result: the coordinator refuses results for fenced attempts.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [StopReason.superseded, .notAssignedToNode, .unknownAttempt])
func aFencingStopEndsTheRunWithoutAResult(reason: StopReason) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(attempts: [
      AttemptAnswer(reference: offer.reference, status: .stop(reason, cancel: nil))
    ]))
  try await eventually { try setup.attempt(offer.reference)?.phase == .fenced }
  // The fence is recorded before it is logged, so the log line may come a moment after the phase.
  try await eventually { setup.log.entries("attempt_fenced").count == 1 }
  #expect(try setup.database.withConnection { try $0.pendingResults() }.isEmpty)
  #expect(try setup.events().contains { $0.event == .fenced && $0.reason == reason.rawValue })
}

/// `job_expired` is obeyed only once the spec's own expiry is more than 120 s past on the worker's clock.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anExpiryStopIsObeyedOnlyPastTheSpecsExpiry() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine, lifetime: 600)
  let expired = try setup.reply(attempts: [
    AttemptAnswer(reference: offer.reference, status: .stop(.jobExpired, cancel: nil))
  ])
  setup.fleet.clock.advance(by: 600 + 120)
  try await setup.heartbeatRound(engine, reply: expired)
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
  #expect(setup.log.entries("stop_not_obeyed").map { $0.metadata["reason"] } == ["job_expired"])
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(engine, reply: expired)
  let result = try await setup.transport.next()
  let body = try StrictJSONBody.decode(ResultBody.self, from: try result.object.body)
  #expect(
    ResultBody.Expected(outcome: body.outcome, exitCode: body.exitCode, reason: body.reason)
      == .init(outcome: .cancelled, exitCode: nil, reason: "job_expired"))
}

/// Answers for attempts the heartbeat did not list are ignored and logged.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAnswerForAnAttemptNotListedIsIgnored() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(attempts: [AttemptAnswer(reference: offer.reference, status: .started)]))
  #expect(try setup.attempt(offer.reference)?.phase == .admitted)
  #expect(setup.log.entries("unexpected_attempt_reply").count == 1)
}

/// A newer roster that suspends the job's submitter stops its run, reported `cancelled` with reason
/// `submitter_not_active`, and refuses its offers never started.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSuspendedSubmitterStopsItsWork() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let running = try await setup.running(on: engine)
  let asked = try await setup.startRequested(on: engine)
  let suspended = try setup.fleet.successor(of: setup.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].status = .suspended
    }
  }
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(
      attempts: [AttemptAnswer(reference: running.reference, status: .started)],
      rosters: DeliveredRosters(
        rosters: [suspended.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: suspended))
    ))
  try await eventually { try setup.attempt(running.reference)?.phase == .finished }
  #expect(try setup.attempt(asked.reference)?.phase == .refusing)
  let results = try setup.database.withConnection { try $0.pendingResults() }
  #expect(
    Set(results.map { "\($0.reference.jobID) \($0.outcome.rawValue) \($0.reason ?? "none")" }) == [
      "\(running.jobID) cancelled submitter_not_active", "\(asked.jobID) refused submitter_not_active",
    ])
}

/// How a newer roster can take this node out of service.
enum NodeRemoval: CaseIterable, Sendable {
  case suspended, removed
}

/// A newer roster that suspends this node, or no longer lists it, stops claiming and every run; results stay in
/// the outbox.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: NodeRemoval.allCases)
func aNodeOutOfServiceStopsEverything(removal: NodeRemoval) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let running = try await setup.running(on: engine)
  let suspended = try setup.fleet.successor(of: setup.fleet.roster) { document in
    switch removal {
    case .suspended:
      for index in document.identities.indices where document.identities[index].id == Fleet.mac {
        document.identities[index].status = .suspended
      }
    case .removed:
      document.identities.removeAll { $0.id == Fleet.mac }
    }
  }
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(
      attempts: [AttemptAnswer(reference: running.reference, status: .started)],
      rosters: DeliveredRosters(
        rosters: [suspended.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: suspended))
    ))
  try await eventually { try setup.attempt(running.reference)?.phase == .finished }
  let results = try setup.database.withConnection { try $0.pendingResults() }
  #expect(results.map(\.outcome) == [.infrastructureFailure])
  #expect(results.map(\.reason) == ["node_not_active"])
  #expect(try await engine.claim() == .notClaiming)
}

/// A roster listing this node under another key only stops claims: the run goes on.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aKeyMismatchOnlyStopsClaims() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let running = try await setup.running(on: engine)
  let otherKey = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  let rekeyed = try setup.fleet.successor(of: setup.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].identityKey.publicKey = otherKey
    }
  }
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(
      attempts: [AttemptAnswer(reference: running.reference, status: .started)],
      rosters: DeliveredRosters(
        rosters: [rekeyed.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: rekeyed))
    ))
  // Read at one point on the engine: a stop would show as a stop request, or as the run gone.
  #expect(await engine.isRunningUnstopped(running.reference))
  #expect(try setup.attempt(running.reference)?.phase == .executing)
  #expect(try await engine.claim() == .notClaiming)
}

extension WorkerEngine {
  func isRunningUnstopped(_ reference: AttemptReference) -> Bool {
    executions[reference] != nil && stopRequests[reference] == nil
  }
}

extension EngineSetup {
  /// An admitted offer whose start is sent and never answered.
  func startRequested(on engine: WorkerEngine) async throws -> Offer {
    let offer = try fleet.offer(try fleet.diagnosticSpec(memoryBytes: 1 << 20))
    #expect(try await engine.admit(offer) == .admitted)
    _ = Task { try await engine.start(offer.reference) }
    _ = try await transport.next { if case .start = $0 { return true } else { return false } }
    return offer
  }

  /// An attempt told started and running a long diagnostic task.
  func running(on engine: WorkerEngine, lifetime: Int64 = 3600, runSeconds: Int64 = 1_000) async throws
    -> Offer
  {
    let offer = try fleet.offer(
      try fleet.diagnosticSpec(runSeconds: runSeconds, maxRuntimeSeconds: 2 * runSeconds, lifetime: lifetime))
    try await started(offer, on: engine)
    try await eventually { try attempt(offer.reference)?.phase == .executing }
    return offer
  }
}
