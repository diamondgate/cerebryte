import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// A worker with no roster signs under version 0 and epoch 0; the refusal carries the chain, and the worker signs
/// again at once under what it adopted. Every fresh worker starts this way, so the refusal is logged at info.
@Test(.timeLimit(.minutes(1))) func aWorkerWithNoRosterCatchesUpFromAStaleEpochRefusal() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let round = Task { try await engine.heartbeat() }
  let first = try await setup.transport.next()
  #expect(try first.object.header.rosterVersion == 0)
  #expect(try first.object.header.epoch == 0)
  first.answer(.refused(CoordinatorProblem(status: 403, reason: "stale_epoch", rosters: try setup.chain())))
  let second = try await setup.transport.next()
  #expect(try second.object.header.rosterVersion == 1)
  #expect(try second.object.header.epoch == 1)
  second.answer(.heartbeat(try setup.reply()))
  try await value(of: round)
  #expect(await engine.heldRosterVersion == 1)
  #expect(setup.log.entries("heartbeat_refused").map(\.level) == [.info])
}

/// A worker that holds a roster and is refused as `stale_epoch` with the rosters to catch up from has fallen behind
/// an epoch rise: it adopts them and signs again, and the refusal is a warning.
@Test(.timeLimit(.minutes(1))) func aStaleEpochRefusalWithARosterHeldIsAWarning() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let raised = try setup.fleet.successor(of: setup.fleet.roster) { $0.epoch = 2 }
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.next().answer(
    .refused(
      CoordinatorProblem(
        status: 403, reason: "stale_epoch",
        rosters: DeliveredRosters(
          rosters: [raised.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: raised)))))
  let again = try await setup.transport.nextHeartbeat()
  #expect(try again.object.header.epoch == 2)
  again.answer(
    .heartbeat(try setup.reply(rosters: DeliveredRosters(rosters: [], rosterVersion: 2, checkpoint: nil))))
  try await value(of: round)
  #expect(setup.log.entries("heartbeat_refused").map(\.level) == [.warning])
  #expect(setup.log.entries("standing_refused").isEmpty)
}

/// One heartbeat round refused with `reason`.
private func refusedHeartbeat(_ engine: WorkerEngine, in setup: EngineSetup, reason: String) async throws {
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(.refused(CoordinatorProblem(status: 403, reason: reason)))
  try await value(of: round)
}

/// A heartbeat refused for the node's standing (docs/spec/worker.md, "Claiming"): `signer_not_active`,
/// `signer_expired`, or `stale_epoch` carrying no rosters to a worker that holds one. The worker claims nothing,
/// logs it once, and raises no outage while the refusals go on, since the coordinator answers; once they stop, the
/// outage is raised as ever. An accepted heartbeat ends it, and the worker claims again.
@Test(.timeLimit(.minutes(1)), arguments: ["signer_not_active", "signer_expired", "stale_epoch"])
func aHeartbeatRefusedForStandingPausesClaimsUntilOneIsAccepted(reason: String) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  for _ in 0..<3 {
    setup.clock.advance(by: .seconds(threshold))
    try await refusedHeartbeat(engine, in: setup, reason: reason)
    await engine.watch()
  }
  #expect(setup.alerts.all.isEmpty)
  #expect(setup.log.entries("standing_refused").map { $0.metadata["reason"] } == ["\(reason)"])
  #expect(setup.log.entries("heartbeat_refused").isEmpty)
  #expect(try await engine.claim() == .notClaiming)
  #expect(setup.transport.sent == 4)

  setup.clock.advance(by: .seconds(threshold + 1))
  await engine.watch()
  #expect(setup.alerts.all == [.coordinatorUnreachable(unansweredSeconds: threshold + 1)])

  try await setup.heartbeatRound(engine, reply: try setup.reply())
  #expect(setup.log.entries("standing_restored").count == 1)
  #expect(setup.log.entries("coordinator_reachable").count == 1)
  let claiming = Task { try await engine.claim() }
  try await setup.transport.next { if case .claim = $0 { true } else { false } }.answer(.noOffer)
  #expect(try await value(of: claiming) == .noOffer)
  // A new episode is logged again.
  try await refusedHeartbeat(engine, in: setup, reason: reason)
  #expect(setup.log.entries("standing_refused").count == 2)
}

/// A standing refusal is not acted on: the attempts running go on, and their results are still sent.
@Test(.timeLimit(.minutes(1))) func aHeartbeatRefusedForStandingStopsNoRunningAttempt() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let offer = try await setup.running(on: engine)
  try await refusedHeartbeat(engine, in: setup, reason: "signer_not_active")
  try await refusedHeartbeat(engine, in: setup, reason: "signer_not_active")
  #expect(try setup.attempt(offer.reference)?.phase == .executing)
  #expect(try setup.events().allSatisfy { $0.event != .fenced && $0.event != .finished })
}

/// A node the coordinator refuses for its standing is expected to have no prekey there: nothing is raised.
@Test(.timeLimit(.minutes(1))) func aHeartbeatRefusedForStandingRaisesNoUnpublishedPrekey() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  await engine.coordinatorHolds(nil)
  try await refusedHeartbeat(engine, in: setup, reason: "signer_not_active")
  await engine.watch()
  setup.clock.advance(by: .seconds(900))
  try await refusedHeartbeat(engine, in: setup, reason: "signer_not_active")
  await engine.watch()
  #expect(!setup.alerts.all.contains { if case .prekeyUnpublished = $0 { true } else { false } })
}

/// A worker with no roster refused as `stale_epoch` is bootstrapping, not out of standing.
@Test(.timeLimit(.minutes(1))) func aStaleEpochRefusalWithNoRosterHeldIsNoStandingRefusal() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await refusedHeartbeat(engine, in: setup, reason: "stale_epoch")
  #expect(setup.log.entries("standing_refused").isEmpty)
  #expect(setup.log.entries("heartbeat_refused").map(\.level) == [.info])
}

/// A reply that leaves the worker behind the coordinator's roster is followed at once by another heartbeat.
@Test(.timeLimit(.minutes(1))) func aWorkerBehindAfterAReplyHeartbeatsAgainAtOnce() async throws {
  let setup = try EngineSetup()
  let second = try setup.fleet.successor(of: setup.fleet.roster) { $0.identities[0].labels = ["second"] }
  let engine = try setup.engine()
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.next().answer(
    .heartbeat(
      try setup.reply(
        rosters: DeliveredRosters(rosters: [setup.fleet.roster.encoded], rosterVersion: 2, checkpoint: nil))))
  let again = try await setup.transport.next()
  #expect(try again.object.header.rosterVersion == 1)
  again.answer(
    .heartbeat(
      try setup.reply(
        rosters: DeliveredRosters(
          rosters: [second.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: second)))))
  try await value(of: round)
  #expect(await engine.heldRosterVersion == 2)
  #expect(setup.transport.sent == 2)
}

/// A lost reply may mean the coordinator took the heartbeat, so the same bytes would be refused as a replay: each
/// retry is a fresh heartbeat, after a back-off that honors `Retry-After`.
@Test(.timeLimit(.minutes(1))) func aHeartbeatWithNoAnswerIsSignedAfreshAfterABackOff() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let round = Task { try await engine.heartbeat() }
  let first = try await setup.transport.next()
  first.answer(.unreachable)
  try await setup.advanceSleeper(by: .milliseconds(500))
  let second = try await setup.transport.next()
  #expect(second.request.object != first.request.object)
  second.answer(.refused(CoordinatorProblem(status: 503, reason: "store_unavailable", retryAfterSeconds: 7)))
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.clock.advance(by: .milliseconds(6_900))
  #expect(!setup.transport.hasPending)
  try await setup.advanceSleeper(by: .milliseconds(100))
  let third = try await setup.transport.next()
  #expect(third.request.object != second.request.object)
  third.answer(.heartbeat(try setup.reply()))
  try await value(of: round)
}

/// `roster_changed`: apply the rosters it carries, then send the same bytes again; counted and logged, not raised.
@Test(.timeLimit(.minutes(1))) func rosterChangedResendsTheSameHeartbeatAfterApplyingItsRosters() async throws
{
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let round = Task { try await engine.heartbeat() }
  let first = try await setup.transport.next()
  first.answer(
    .refused(CoordinatorProblem(status: 409, reason: "roster_changed", rosters: try setup.chain())))
  try await eventually { setup.clock.sleeperCount == 1 }
  #expect(await engine.heldRosterVersion == 1)
  try await setup.advanceSleeper(by: .milliseconds(500))
  let again = try await setup.transport.next()
  #expect(again.request.object == first.request.object)
  again.answer(.heartbeat(try setup.reply()))
  try await value(of: round)
  #expect(
    engine.metrics.series(MetricCatalog.workerRequestsResentTotal)
      == [["object_type": "heartbeat", "reason": "roster_changed"]: 1])
  #expect(
    setup.log.entries("request_resent_roster_changed").map { $0.metadata["object_type"] } == ["heartbeat"])
  #expect(setup.alerts.all.isEmpty)
}

/// A definitive refusal ends the round; with no new roster nothing is sent again.
@Test(.timeLimit(.minutes(1))) func aDefinitiveHeartbeatRefusalEndsTheRound() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.next().answer(.refused(CoordinatorProblem(status: 401, reason: "unknown_signer")))
  try await value(of: round)
  #expect(setup.transport.sent == 1)
  #expect(setup.log.entries("heartbeat_refused").map { $0.metadata["reason"] } == ["unknown_signer"])
}

/// The heartbeat reports the detected capacity and lists the attempts asked to start, started, or ended with the
/// result unanswered.
@Test(.timeLimit(.minutes(1))) func theHeartbeatReportsCapacityAndListsLiveAttempts() async throws {
  let setup = try EngineSetup()
  try setup.database.withConnection { connection throws in
    for (number, phase) in [(1, AttemptPhase.admitted), (2, .startRequested), (3, .startRequested)] {
      #expect(try connection.insertAttempt(sampleAttempt(number: Int64(number), jobID: "\(number)".jobID)))
      if phase == .startRequested {
        let reference = AttemptReference(jobID: "\(number)".jobID, attempt: Int64(number))
        #expect(try connection.move(reference, from: .admitted, to: .startRequested, at: Fleet.start))
      }
    }
    let refusing = AttemptReference(jobID: "3".jobID, attempt: 3)
    #expect(try connection.move(refusing, from: .startRequested, to: .refusing, at: Fleet.start))
  }
  let engine = try setup.engine()
  let round = Task { try await engine.heartbeat() }
  let request = try await setup.transport.next()
  let body = try request.body(HeartbeatBody.self)
  #expect(body.capacity == setup.capacity)
  #expect(body.running == [AttemptReference(jobID: "2".jobID, attempt: 2)])
  #expect(try request.object.header.signer == .rosterKey(Fleet.mac))
  #expect(try request.object.header.expiresAt - request.object.header.issuedAt == 120)
  request.answer(.heartbeat(try setup.reply()))
  try await value(of: round)
}

/// No claim before a heartbeat is answered, or while the roster does not let the node claim; a claim waits no
/// longer than 25 s or the last reply's maximum.
@Test(.timeLimit(.minutes(1))) func claimsWaitAsTheReplyAllowsAndOnlyWhenPermitted() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  #expect(try await engine.claim() == .notClaiming)

  // A roster but no checkpoint: no claims.
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.next().answer(
    .heartbeat(
      try setup.reply(
        rosters: DeliveredRosters(rosters: [setup.fleet.roster.encoded], rosterVersion: 1, checkpoint: nil))))
  try await value(of: round)
  #expect(try await engine.claim() == .notClaiming)

  // The coordinator's maximum is held to 1...25 s by default, so a claim never asks for no wait at all.
  for (maximum, wait) in [(Int64(10), Int64(10)), (60, 25), (0, 1), (-5, 1)] {
    try await setup.heartbeatRound(engine, reply: try setup.reply(maximumClaimWaitSeconds: maximum))
    let claim = Task { try await engine.claim() }
    let request = try await setup.transport.next()
    #expect(try request.body(ClaimBody.self).waitSeconds == wait)
    #expect(try request.object.header.objectType == .jobClaim)
    request.answer(.noOffer)
    #expect(try await value(of: claim) == .noOffer)
  }
  #expect(setup.transport.sent == 9)
}

/// A claim is sent again unchanged after a failure while it is valid, so a lost answer gets the same offer; once
/// expired it is signed afresh. A definitive refusal ends it.
@Test(.timeLimit(.minutes(1))) func aClaimIsResentUnchangedWhileValid() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let claim = Task { try await engine.claim() }
  let first = try await setup.transport.next()
  first.answer(.unreachable)
  try await setup.advanceSleeper(by: .milliseconds(500))
  let second = try await setup.transport.next()
  #expect(second.request.object == first.request.object)
  second.answer(.refused(CoordinatorProblem(status: 409, reason: "roster_changed")))
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.fleet.clock.advance(by: 120)
  try await setup.advanceSleeper(by: .seconds(1))
  let third = try await setup.transport.next()
  #expect(third.request.object != first.request.object)
  #expect(try third.object.header.issuedAt == Fleet.start + 120)
  third.answer(.refused(CoordinatorProblem(status: 403, reason: "permission_not_granted")))
  #expect(try await value(of: claim) == .refused("permission_not_granted"))
  #expect(
    engine.metrics.series(MetricCatalog.workerRequestsResentTotal)
      == [["object_type": "job-claim", "reason": "roster_changed"]: 1])
}

/// A claim is sent again only while the roster still permits claims: one whose roster went past the bound during its
/// back-off, as a coordinator answering `rate_limited` until it does could bring about, is not sent again.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [.unreachable, .refused(CoordinatorProblem(status: 429, reason: "rate_limited"))]
    as [CoordinatorAnswer])
func aClaimIsNotSentAgainOnceTheRosterIsPastTheBound(answer: CoordinatorAnswer) async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let claim = Task { try await engine.claim() }
  let isClaim = { (request: CoordinatorRequest) -> Bool in
    if case .claim = request { return true }
    return false
  }
  try await setup.transport.next(where: isClaim).answer(answer)
  try await eventually { setup.clock.sleeperCount == 1 }
  let sent = setup.transport.sent
  setup.fleet.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  try await setup.advanceSleeper(by: .seconds(1))
  #expect(try await value(of: claim) == .notClaiming)
  #expect(setup.transport.sent == sent)
  #expect(!setup.transport.hasPending(where: isClaim))
}

/// A claim is not sent again once a heartbeat during its back-off is refused for the node's standing.
@Test(.timeLimit(.minutes(1))) func aClaimIsNotSentAgainOnceTheHeartbeatIsRefusedForStanding() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let claim = Task { try await engine.claim() }
  let isClaim = { (request: CoordinatorRequest) -> Bool in
    if case .claim = request { return true }
    return false
  }
  try await setup.transport.next(where: isClaim).answer(.unreachable)
  try await eventually { setup.clock.sleeperCount == 1 }
  try await refusedHeartbeat(engine, in: setup, reason: "signer_not_active")
  let sent = setup.transport.sent
  try await setup.advanceSleeper(by: .seconds(1))
  #expect(try await value(of: claim) == .notClaiming)
  #expect(setup.transport.sent == sent)
  #expect(!setup.transport.hasPending(where: isClaim))
}

/// A node whose clock ran ahead with the coordinator's has every claim refused `signed_before_reset` until its clock
/// passes its floor, so that refusal is logged once until a claim is answered otherwise, and any other refusal every
/// time; the coordinator counts each one.
@Test(.timeLimit(.minutes(1))) func aClaimSignedBeforeAResetIsLoggedOncePerEpisode() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let early = CoordinatorAnswer.refused(CoordinatorProblem(status: 409, reason: "signed_before_reset"))
  let notGranted = CoordinatorAnswer.refused(
    CoordinatorProblem(status: 403, reason: "permission_not_granted"))
  let offer = CoordinatorAnswer.offer(try setup.fleet.offer(try setup.fleet.diagnosticSpec()))
  let answers = [early, early, .noOffer, early, early, offer, early, notGranted, notGranted, early]
  for answer in answers {
    let claim = Task { try await engine.claim() }
    try await setup.transport.next().answer(answer)
    _ = try await value(of: claim)
  }
  #expect(
    setup.log.entries("claim_refused").map { $0.metadata["reason"] } == [
      "signed_before_reset", "signed_before_reset", "signed_before_reset", "permission_not_granted",
      "permission_not_granted", "signed_before_reset",
    ])
}

/// Heartbeats go every 15 s on the worker's own clock, whatever the wall clock does; a worker with nothing to
/// claim yet tries again on the same cadence.
@Test(.timeLimit(.minutes(1))) func theWorkerHeartbeatsEvery15Seconds() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let running = Task { try? await engine.run() }
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply(rosters: try setup.chain())))
  // All four loops wait: the heartbeat for its next turn, the claim for a heartbeat to have been answered, the
  // watch and the report for their next turns.
  try await eventually { setup.clock.sleeperCount == 4 }
  setup.fleet.clock.advance(by: 3600)
  setup.clock.advance(by: .milliseconds(14_999))
  #expect(!setup.transport.hasPending)
  setup.clock.advance(by: .milliseconds(1))
  let second = try await setup.transport.nextHeartbeat()
  #expect(try second.object.header.issuedAt == Fleet.start + 3600)
  let claim = try await setup.transport.next()
  #expect(try claim.object.header.objectType == .jobClaim)
  running.cancel()
  second.answer(.unreachable)
  claim.answer(.unreachable)
  try await value(of: Task { await running.value })
}

/// The worker's state, a coordinator answered by hand, and clocks moved by hand.
struct EngineSetup {
  let fleet: Fleet
  let database: Database
  let transport = ScriptedTransport()
  let clock = ManualSleepClock()
  let log = CapturedLog()
  let alerts = CapturedAlerts()
  let memory = FakeMemoryWatch()
  let capacity = Capacity(memoryBytes: 8 << 30, cpuMillis: 4000, gpus: 1, macosVMSlots: 0)
  /// Nil for the built-in executor on the test's sleep clock.
  let executor: (any TaskExecutor)?
  let alertThresholds: WorkerAlertThresholds
  let limits: WorkerLimits
  /// Holds the worker's prekey files.
  let stateDirectory: TemporaryDirectory
  let prekeyFiles: PrekeyFiles
  /// The prekey the worker starts with, which the coordinator holds unless a test says otherwise: the node's
  /// standing prekey, which job specs are sealed to. One the worker never held when it starts with none.
  let prekeyID: UUID
  /// The worker's clocks: the fleet's clock under a guard that follows it, unless a test says otherwise. Each
  /// engine made is a start, with a guard of its own on the database.
  let clocks: NodeClocks

  init(
    _ fleet: Fleet? = nil, database: Database? = nil, executor: (any TaskExecutor)? = nil,
    alertThresholds: WorkerAlertThresholds = .standard, limits: WorkerLimits = .standard,
    stateDirectory: TemporaryDirectory? = nil, installPrekey: Bool = true, clocks: NodeClocks? = nil
  ) throws {
    self.fleet = try fleet ?? Fleet()
    self.clocks = clocks ?? .worker(following: self.fleet.clock)
    self.database = try database ?? inMemoryWorkerDatabase()
    self.executor = executor
    self.alertThresholds = alertThresholds
    self.limits = limits
    self.stateDirectory = try stateDirectory ?? TemporaryDirectory()
    prekeyFiles = PrekeyFiles(stateDirectory: self.stateDirectory.path)
    let existing = try prekeyFiles.load(nodeID: Fleet.mac)
    if let first = existing.first {
      prekeyID = first.id
    } else if !installPrekey {
      prekeyID = UUID()
    } else {
      prekeyID = try prekeyFiles.store(
        key: try Fleet.prekeyKey(for: Fleet.mac),
        object: try self.fleet.standingPrekey(for: Fleet.mac).encoded,
        nodeID: Fleet.mac
      ).id
    }
  }

  /// A new engine, as a process starting on this state would make it: with a registry of its own, and a clock guard
  /// awaiting the worker's measure from its start. It reaches the coordinator through `transport`, or the one the
  /// test answers by hand when none is given.
  func engine(transport: (any CoordinatorTransport)? = nil) throws -> WorkerEngine {
    let clockGuard = try clocks.clockGuard(on: database)
    clockGuard.observeAgreement(.unsure)
    return try WorkerEngine(
      WorkerEnvironment(
        identity: fleet.nodeIdentity(), trust: fleet.fleetTrust, database: database, prekeyFiles: prekeyFiles,
        clockResetHandoff: ClockResetHandoff(stateDirectory: stateDirectory.path), capacity: capacity,
        metrics: MetricRegistry(
          role: .worker, nodeID: MetricNodeID(Fleet.mac), startedAt: Double(fleet.clock.unixSeconds)),
        transport: transport ?? self.transport, executor: executor ?? DiagnosticExecutor(clock: clock),
        memory: memory,
        clockGuard: clockGuard,
        clock: clock, alertThresholds: alertThresholds, limits: limits, alerts: alerts.sink,
        logger: log.logger,
        random: { 0.5 }))
  }

  /// The genesis roster and a checkpoint of it.
  func chain() throws -> DeliveredRosters {
    DeliveredRosters(
      rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: try fleet.checkpoint(of: fleet.roster))
  }

  /// - Parameter prekeyID: the prekey the coordinator holds for the node; the one the worker started with unless
  ///   given.
  /// - Parameter clock: the coordinator's times of the exchange; unless given, both the fleet's clock as the reply
  ///   is made, which a heartbeat signed and answered then measures as no offset, opening the worker's start gate.
  ///   `.some(nil)` for a reply without them.
  /// - Parameter clockStanding: the node's clock standing as the coordinator reports it; none unless given.
  func reply(
    attempts: [AttemptAnswer] = [], maximumClaimWaitSeconds: Int64 = 25, rosters: DeliveredRosters? = nil,
    prekeyID: UUID?? = nil, clock: CoordinatorTimes?? = nil, clockStanding: ReportedClockStanding? = nil
  ) throws -> HeartbeatReply {
    let now = wholeMilliseconds(fleet.clock.now())
    return HeartbeatReply(
      attempts: attempts, maximumClaimWaitSeconds: maximumClaimWaitSeconds,
      rosters: try rosters
        ?? DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: fleet.checkpoint(of: fleet.roster)),
      prekeyID: prekeyID ?? self.prekeyID, clock: clock ?? CoordinatorTimes(receivedAt: now, repliedAt: now),
      clockStanding: clockStanding)
  }

  /// Runs one heartbeat round answered with `reply`.
  func heartbeatRound(_ engine: WorkerEngine, reply: HeartbeatReply) async throws {
    let round = Task { try await engine.heartbeat() }
    try await transport.nextHeartbeat().answer(.heartbeat(reply))
    try await value(of: round)
  }

  /// Moves the sleep clock once a task sleeps on it.
  func advanceSleeper(by duration: Duration) async throws {
    try await eventually { clock.sleeperCount > 0 }
    clock.advance(by: duration)
  }
}

extension String {
  /// A job id made from this label: its bytes in hex, padded to 32 bytes.
  var jobID: String {
    let hex = utf8.map { String(format: "%02x", $0) }.joined()
    return String(repeating: "0", count: max(0, 64 - hex.count)) + hex
  }
}
