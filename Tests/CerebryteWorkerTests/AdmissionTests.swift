import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// A verified offer is recorded as admitted, with its spec's replay record, and logged; its start is sent, and once
/// answered the attempt is told started.
@Test(.timeLimit(.minutes(1))) func aVerifiedOfferIsAdmittedThenStarted() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  let admitted = try #require(try setup.attempt(offer.reference))
  #expect(admitted.phase == .admitted)
  #expect(admitted.spec == offer.jobSpec)
  #expect(admitted.submitter == Fleet.laptop)
  #expect(admitted.resources.memoryBytes == 1 << 30)
  #expect(try setup.events().map(\.event).contains(.admitted))

  let start = Task { try await engine.start(offer.reference) }
  let request = try await setup.transport.next()
  #expect(request.request == .start(request.request.object, offer.reference))
  #expect(try request.body(AttemptReference.self) == offer.reference)
  #expect(try setup.attempt(offer.reference)?.phase == .startRequested)
  request.answer(.accepted)
  #expect(try await value(of: start) == .toldStarted)
  #expect(try setup.events().contains { $0.event == .toldStarted && $0.reason == "start_accepted" })
}

/// Under a development roster every acceptance is recorded and logged, repeats included.
@Test(.timeLimit(.minutes(1))) func aSpecAcceptedUnderTheDevelopmentRosterIsRecorded() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  #expect(try setup.events().contains { $0.event == .developmentKeyAccepted && $0.reason == "job-spec" })
  #expect(setup.log.entries("development_key_accepted").count == 1)
}

/// A refused offer becomes a signed `refused` result in the outbox, under the job id as offered; an attempt below 1
/// is only recorded, since no result can name it.
@Test(.timeLimit(.minutes(1))) func aRefusedOfferQueuesARefusedResult() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let unsupported = try setup.fleet.offer(
    try setup.fleet.diagnosticSpec(task: .unsupported(kind: "shell", members: [:])))
  #expect(try await engine.admit(unsupported) == .refused("unsupported_task"))
  let mismatched = try setup.fleet.offer(try setup.fleet.diagnosticSpec(), jobID: "not-the-hash")
  #expect(try await engine.admit(mismatched) == .refused("offer_mismatch"))
  let attemptZero = try setup.fleet.offer(try setup.fleet.diagnosticSpec(), attempt: 0)
  #expect(try await engine.admit(attemptZero) == .refused("offer_mismatch"))

  let results = try setup.database.withConnection { try $0.pendingResults() }
  #expect(results.map(\.reference) == [unsupported.reference, mismatched.reference])
  #expect(results.map(\.outcome) == [.refused, .refused])
  #expect(results.map(\.reason) == ["unsupported_task", "offer_mismatch"])
  let body = try StrictJSONBody.decode(
    ResultBody.self, from: try SignedObject(parsing: results[1].object).body)
  #expect(body == ResultBody(jobID: "not-the-hash", attempt: 1, outcome: .refused, reason: "offer_mismatch"))
  #expect(try SignedObject(parsing: results[0].object).header.objectType == .attemptResult)
  #expect(try setup.events().filter { $0.event == .refused }.count == 3)
  #expect(try setup.database.withConnection { try $0.heldResources() }.memoryBytes == 0)
}

/// Two offers that fit alone but not together: the second is refused for capacity, counting what the first holds.
@Test(.timeLimit(.minutes(1))) func offersThatTogetherExceedCapacityAreRefused() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let first = try setup.fleet.offer(try setup.fleet.diagnosticSpec(memoryBytes: 5 << 30))
  let second = try setup.fleet.offer(try setup.fleet.diagnosticSpec(memoryBytes: 5 << 30))
  #expect(try await engine.admit(first) == .admitted)
  #expect(try await engine.admit(second) == .refused("insufficient_capacity"))
}

/// A roster with no checkpoint within 24 hours admits nothing: refused, since the offer is in hand.
@Test(.timeLimit(.minutes(1))) func aStaleRosterRefusesWork() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  setup.fleet.clock.advance(by: 86_401)
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .refused("roster_stale_for_work"))
}

/// The same offer again, as a resent claim returns it, is ignored: never refused, never recorded twice.
@Test(.timeLimit(.minutes(1))) func aDuplicateOfferIsIgnored() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  #expect(try await engine.admit(offer) == .duplicate)
  #expect(try setup.database.withConnection { try $0.pendingResults() }.isEmpty)
  #expect(setup.log.entries("duplicate_offer").count == 1)
}

/// A spec signed under a roster the worker does not hold yet waits for it: the worker heartbeats at once and admits
/// the offer under the roster it fetched.
@Test(.timeLimit(.minutes(1))) func aSpecUnderANewerRosterFetchesIt() async throws {
  let setup = try EngineSetup()
  let second = try setup.fleet.successor(of: setup.fleet.roster) { $0.identities[0].labels = ["second"] }
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec(rosterVersion: 2))
  let admission = Task { try await engine.admit(offer) }
  let heartbeat = try await setup.transport.next()
  #expect(try heartbeat.object.header.objectType == .heartbeat)
  heartbeat.answer(
    .heartbeat(
      try setup.reply(
        rosters: DeliveredRosters(
          rosters: [second.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: second)))))
  #expect(try await value(of: admission) == .admitted)
}

/// A roster adopted between the check and the record: the record is refused by the verifier it was checked with,
/// and the offer is checked again under the new roster and admitted.
@Test(.timeLimit(.minutes(1))) func aRosterAdoptedBeforeTheRecordChecksAgain() async throws {
  let setup = try EngineSetup()
  let second = try setup.fleet.successor(of: setup.fleet.roster) { $0.identities[0].labels = ["second"] }
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  guard case .admitted(let checked) = try await engine.check(offer) else {
    Issue.record("not admitted")
    return
  }
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(
      rosters: DeliveredRosters(
        rosters: [second.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: second))))
  #expect(try await engine.record(offer, checked) == .checkAgain)
  #expect(try setup.attempt(offer.reference) == nil)
  #expect(try await engine.admit(offer) == .admitted)
}

/// The spec's replay record and the attempt are written in one transaction: an attempt the job's history no longer
/// allows leaves no replay record behind, and the offer is checked again.
@Test(.timeLimit(.minutes(1))) func anAttemptRefusedAtTheRecordLeavesNoReplayRecord() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let spec = try setup.fleet.diagnosticSpec()
  let offer = try setup.fleet.offer(spec, attempt: 2)
  guard case .admitted(let checked) = try await engine.check(offer) else {
    Issue.record("not admitted")
    return
  }
  let replayRecords = try setup.replayRecords()
  // A later attempt of the job recorded meanwhile.
  try setup.database.withConnection { connection throws in
    #expect(try connection.insertAttempt(sampleAttempt(number: 3, jobID: offer.jobID)))
  }
  #expect(try await engine.record(offer, checked) == .checkAgain)
  #expect(try setup.replayRecords() == replayRecords)
  #expect(try await engine.admit(offer) == .refused("stale_offer"))
}

/// How the coordinator's answer to a start settles the attempt (docs/spec/worker.md, "Start").
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (409, "offer_expired"), (409, "stale_attempt"), (409, "job_expired"), (403, "start_not_permitted"),
    (403, "permission_not_granted"), (409, "over_capacity"), (409, "roster_cap_exceeded"),
  ])
func aStartRefusedDefinitivelyDropsTheAttempt(status: Int, reason: String) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  let start = Task { try await engine.start(offer.reference) }
  try await setup.transport.next().answer(.refused(CoordinatorProblem(status: status, reason: reason)))
  #expect(try await value(of: start) == .dropped(reason))
  #expect(try setup.attempt(offer.reference)?.phase == .dropped)
  #expect(try setup.database.withConnection { try $0.pendingResults() }.isEmpty)
  #expect(try setup.events().contains { $0.event == .dropped && $0.reason == reason })
}

/// A start held back for a roster past the bound is sent again unchanged, and the attempt is told started once it is
/// accepted.
@Test(.timeLimit(.minutes(1))) func aStartHeldBackIsSentAgain() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  let start = Task { try await engine.start(offer.reference) }
  let first = try await setup.transport.next()
  first.answer(.heldBack)
  try await setup.advanceSleeper(by: .milliseconds(500))
  let second = try await setup.transport.next()
  #expect(second.request.object == first.request.object)
  second.answer(.accepted)
  #expect(try await value(of: start) == .toldStarted)
}

/// A start with no answer is sent again unchanged while valid, then signed afresh; `roster_changed` resends it.
@Test(.timeLimit(.minutes(1))) func aStartIsResentUnchangedWhileValid() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(offer) == .admitted)
  let start = Task { try await engine.start(offer.reference) }
  let first = try await setup.transport.next()
  first.answer(.unreachable)
  try await setup.advanceSleeper(by: .milliseconds(500))
  let second = try await setup.transport.next()
  #expect(second.request.object == first.request.object)
  second.answer(.refused(CoordinatorProblem(status: 409, reason: "roster_changed")))
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.fleet.clock.advance(by: 120)
  setup.clock.advance(by: .seconds(1))
  let third = try await setup.transport.next()
  #expect(third.request.object != first.request.object)
  third.answer(.accepted)
  #expect(try await value(of: start) == .toldStarted)
  #expect(
    engine.metrics.series(MetricCatalog.workerRequestsResentTotal)
      == [["object_type": "attempt-start", "reason": "roster_changed"]: 1])
}

extension EngineSetup {
  /// An engine that holds the genesis roster and a checkpoint of it, and has had a heartbeat answered.
  func readyEngine() async throws -> WorkerEngine {
    let engine = try engine()
    try await heartbeatRound(engine, reply: try reply(rosters: try chain()))
    return engine
  }

  func attempt(_ reference: AttemptReference) throws -> WorkerAttempt? {
    try database.withConnection { try $0.attempt(reference) }
  }

  func events() throws -> [WorkerEvent] { try database.withConnection { try $0.events() } }

  func replayRecords() throws -> Int64 {
    try database.withConnection {
      try $0.row("SELECT count(*) FROM replay_entries") { try $0.integer(0) } ?? 0
    }
  }
}

/// An offer refused, or offered again, is not followed by a claim at once: a coordinator that keeps offering what
/// the worker refuses gets claims at a backed-off pace.
@Test(.timeLimit(.minutes(1))) func claimsBackOffAfterAnOfferIsNotAdmitted() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try setup.fleet.offer(
    try setup.fleet.diagnosticSpec(task: .unsupported(kind: "shell", members: [:])))
  let isClaim = { (request: CoordinatorRequest) -> Bool in
    if case .claim = request { return true }
    return false
  }
  let running = Task { try? await engine.run() }
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply()))
  for wait in [Duration.milliseconds(500), .seconds(1)] {
    try await setup.transport.next(where: isClaim).answer(.offer(offer))
    // The heartbeat, the watch, the report and the claim loop's back-off.
    try await eventually { setup.clock.sleeperCount == 4 }
    setup.clock.advance(by: wait - .milliseconds(1))
    #expect(!setup.transport.hasPending(where: isClaim))
    setup.clock.advance(by: .milliseconds(1))
  }
  let claim = try await setup.transport.next(where: isClaim)
  running.cancel()
  claim.answer(.unreachable)
  _ = await running.value
}

/// The claim loop asks to renew its claim session only while it claims nothing, before each wait of a heartbeat
/// interval, so an idle claim session is renewed; never while a claim is out, so no claim waiting for work is cut.
@Test(.timeLimit(.minutes(1))) func theClaimSessionIsRenewedOnlyWhileNoClaimIsOut() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let isClaim = { (request: CoordinatorRequest) -> Bool in
    if case .claim = request { return true }
    return false
  }
  let refusal = CoordinatorProblem(status: 403, reason: "grant_not_held")
  let running = Task { try? await engine.run() }
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply()))
  let first = try await setup.transport.next(where: isClaim)
  #expect(setup.transport.renewals == 0)
  first.answer(.refused(refusal))
  try await eventually { setup.transport.renewals == 1 }
  // The heartbeat, the watch, the report and the claim loop's wait.
  try await eventually { setup.clock.sleeperCount == 4 }
  setup.clock.advance(by: .seconds(JobObjects.heartbeatInterval))
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply()))
  let second = try await setup.transport.next(where: isClaim)
  #expect(setup.transport.renewals == 1)
  second.answer(.refused(refusal))
  try await eventually { setup.transport.renewals == 2 }
  running.cancel()
  _ = await running.value
}

/// A claim answered with no offer much sooner than the wait it asked for is a coordinator not holding claims:
/// the next claim waits under the back-off, which a claim that really waited resets.
@Test(.timeLimit(.minutes(1))) func claimsBackOffAfterAnEmptyAnswerThatDidNotWait() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let isClaim = { (request: CoordinatorRequest) -> Bool in
    if case .claim = request { return true }
    return false
  }
  let running = Task { try? await engine.run() }
  // Claims ask for 10 s, so an answer within 5 s did not wait.
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply(maximumClaimWaitSeconds: 10)))
  let claimed = { try await setup.transport.next(where: isClaim) }
  let backedOff = { (wait: Duration) in
    try await eventually { setup.clock.sleeperCount == 4 }
    setup.clock.advance(by: wait - .milliseconds(1))
    #expect(!setup.transport.hasPending(where: isClaim))
    setup.clock.advance(by: .milliseconds(1))
  }
  // Answered at once: backed off, half a second at the first failure.
  try await claimed().answer(.noOffer)
  try await backedOff(.milliseconds(500))
  // Answered after half the wait: it waited, so the next claim goes at once and the back-off starts over.
  let waited = try await claimed()
  setup.clock.advance(by: .seconds(5))
  waited.answer(.noOffer)
  // Answered after 2 s, more than a second but under half the wait: backed off again from the start.
  let early = try await claimed()
  setup.clock.advance(by: .seconds(2))
  early.answer(.noOffer)
  try await backedOff(.milliseconds(500))
  let last = try await claimed()
  running.cancel()
  last.answer(.unreachable)
  _ = await running.value
}
