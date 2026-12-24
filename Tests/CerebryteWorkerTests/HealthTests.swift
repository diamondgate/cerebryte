import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// Staleness is watched on its own timer: a worker whose heartbeats go unanswered still raises it, and raises
/// the outage itself.
@Test(.timeLimit(.minutes(1))) func aWorkerCutOffRaisesStalenessAndTheOutage() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let running = Task { try? await engine.run() }
  // The heartbeat and the claim wait on a coordinator that never answers; only the watch and the report sleep.
  let heartbeat = try await setup.transport.nextHeartbeat()
  try await eventually { setup.clock.sleeperCount == 2 }
  // Staleness is judged on the wall clock, the outage on the worker's own.
  setup.fleet.clock.advance(by: 86_401)
  setup.clock.advance(by: .seconds(86_401))
  try await eventually { setup.alerts.all.count == 3 }
  #expect(
    setup.alerts.all == [
      .rosterStale(ageSeconds: 86_401, boundSeconds: 900),
      .rosterStale(ageSeconds: 86_401, boundSeconds: 86_400),
      .coordinatorUnreachable(unansweredSeconds: 86_401),
    ])
  running.cancel()
  heartbeat.answer(.unreachable)
  try await value(of: Task { await running.value })
}

/// A heartbeat held back for a roster past the bound, since no session opens past it once the directory has answered
/// with none fresher, says nothing of whether the coordinator can be reached: no outage is raised while the last
/// heartbeat was held back, however long ago the coordinator last answered. One that goes unanswered with the roster
/// stale raises it all the same.
@Test(.timeLimit(.minutes(1))) func aHeartbeatWithheldForAStaleRosterRaisesNoOutage() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  let raised = {
    setup.alerts.all.filter { if case .coordinatorUnreachable = $0 { true } else { false } }
  }
  setup.fleet.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(.heldBack)
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.clock.advance(by: .seconds(threshold + 1))
  let unanswered = try await setup.transport.nextHeartbeat()
  await engine.watch()
  #expect(raised().isEmpty)
  unanswered.answer(.unreachable)
  try await eventually { setup.clock.sleeperCount == 1 }
  await engine.watch()
  #expect(raised() == [.coordinatorUnreachable(unansweredSeconds: threshold + 1)])
  round.cancel()
  await #expect(throws: CancellationError.self) { try await value(of: round) }
}

/// A worker that holds no roster raises the outage even for a heartbeat reported held back: with nothing held, no
/// `roster_stale` would say why it goes quiet.
@Test(.timeLimit(.minutes(1))) func aHeartbeatHeldBackWithNoRosterRaisesTheOutage() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(.heldBack)
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.clock.advance(by: .seconds(threshold + 1))
  let pending = try await setup.transport.nextHeartbeat()
  await engine.watch()
  #expect(setup.alerts.all == [.coordinatorUnreachable(unansweredSeconds: threshold + 1)])
  pending.answer(.heldBack)
  try await eventually { setup.clock.sleeperCount == 1 }
  round.cancel()
  await #expect(throws: CancellationError.self) { try await value(of: round) }
}

/// A heartbeat not sent for any other reason, such as a directory read or a handshake that got no answer, is an
/// outage, with the roster stale or not: past the threshold it is raised. With the roster fresh, a heartbeat held back
/// is one too, since only a roster past the bound holds one back.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(true, .notSent), (false, .notSent), (false, .heldBack)] as [(Bool, CoordinatorAnswer)])
func aHeartbeatNotSentForAnOutageRaisesIt(stale: Bool, answer: CoordinatorAnswer) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  if stale { setup.fleet.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1)) }
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(answer)
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.clock.advance(by: .seconds(threshold + 1))
  let pending = try await setup.transport.nextHeartbeat()
  await engine.watch()
  #expect(
    setup.alerts.all.filter { if case .coordinatorUnreachable = $0 { true } else { false } }
      == [.coordinatorUnreachable(unansweredSeconds: threshold + 1)])
  pending.answer(answer)
  try await eventually { setup.clock.sleeperCount == 1 }
  round.cancel()
  await #expect(throws: CancellationError.self) { try await value(of: round) }
}

/// `coordinator_unreachable` is raised once per outage, once no heartbeat has been answered for longer than the
/// coordinator's suspect threshold; the outage's end is logged.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds, 300])
func anOutageIsRaisedOnceAndItsEndLogged(threshold: Int64) async throws {
  let setup = try EngineSetup(
    alertThresholds: try WorkerAlertThresholds(coordinatorUnreachableAfterSeconds: threshold))
  let engine = try await setup.readyEngine()
  setup.clock.advance(by: .seconds(threshold))
  await engine.watch()
  #expect(setup.alerts.all.isEmpty)
  setup.clock.advance(by: .seconds(1))
  await engine.watch()
  await engine.watch()
  #expect(setup.alerts.all == [.coordinatorUnreachable(unansweredSeconds: threshold + 1)])
  // A 5xx is the coordinator failing, not answering.
  let unavailable = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(
    .refused(CoordinatorProblem(status: 503, reason: "store_unavailable")))
  try await setup.advanceSleeper(by: .seconds(1))
  #expect(setup.log.entries("coordinator_reachable").isEmpty)
  setup.clock.advance(by: .seconds(8))
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply()))
  try await value(of: unavailable)
  #expect(
    setup.log.entries("coordinator_reachable").map { $0.metadata["unanswered_seconds"] }
      == ["\(threshold + 10)"])
  setup.clock.advance(by: .seconds(threshold + 1))
  await engine.watch()
  #expect(setup.alerts.all.count == 2)
}

/// Outages and alert intervals are timed on the worker's own clock: a wall clock that steps neither raises an
/// outage nor ends one.
@Test(.timeLimit(.minutes(1))) func aSteppingWallClockRaisesNoOutage() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  setup.fleet.clock.advance(by: 600)
  await engine.watch()
  setup.fleet.clock.advance(by: -1_200)
  await engine.watch()
  #expect(!setup.alerts.all.contains { if case .coordinatorUnreachable = $0 { true } else { false } })
  setup.clock.advance(by: .seconds(WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds + 1))
  await engine.watch()
  #expect(setup.alerts.all.contains(.coordinatorUnreachable(unansweredSeconds: 61)))
}

/// Fencing now and then is the coordinator doing its job; three fenced attempts within an hour on one node is
/// raised, once per hour.
@Test(.timeLimit(.minutes(1)), arguments: [WorkerAlertThresholds.standard, try customFencing()])
func repeatedFencingIsRaisedOncePerWindow(thresholds: WorkerAlertThresholds) async throws {
  let setup = try EngineSetup(alertThresholds: thresholds)
  let engine = try await setup.readyEngine()
  for _ in 1...(thresholds.fencedAttemptsCount + 1) {
    try await setup.fence(try await setup.running(on: engine), on: engine)
    setup.fleet.clock.advance(by: 10)
  }
  #expect(
    setup.alerts.all == [
      .attemptsFencedRepeatedly(
        count: Int(thresholds.fencedAttemptsCount), windowSeconds: thresholds.fencedAttemptsWindowSeconds)
    ])
}

/// Fenced attempts further apart than the window are not raised.
@Test(.timeLimit(.minutes(1)), arguments: [WorkerAlertThresholds.standard, try customFencing()])
func fencingSpreadBeyondTheWindowIsNotRaised(thresholds: WorkerAlertThresholds) async throws {
  let setup = try EngineSetup(alertThresholds: thresholds)
  let engine = try await setup.readyEngine()
  for _ in 1...thresholds.fencedAttemptsCount {
    try await setup.fence(try await setup.running(on: engine), on: engine)
    // Spaced so that the window never holds the count.
    let spacing = thresholds.fencedAttemptsWindowSeconds / (thresholds.fencedAttemptsCount - 1) + 1
    setup.fleet.clock.advance(by: TimeInterval(spacing))
    try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  }
  #expect(setup.alerts.all.isEmpty)
}

extension EngineSetup {
  func fence(_ offer: Offer, on engine: WorkerEngine) async throws {
    try await heartbeatRound(
      engine,
      reply: try reply(attempts: [
        AttemptAnswer(reference: offer.reference, status: .stop(.superseded, cancel: nil))
      ]))
    try await eventually { try attempt(offer.reference)?.phase == .fenced }
  }
}

/// Thresholds other than the defaults: 2 fenced attempts within 10 minutes.
func customFencing() throws -> WorkerAlertThresholds {
  try WorkerAlertThresholds(fencedAttemptsCount: 2, fencedAttemptsWindowSeconds: 600)
}

/// Alert thresholds are configurable within bounds: positive, and no larger than is useful.
@Test(.timeLimit(.minutes(1))) func alertThresholdsAreValidated() throws {
  let standard = WorkerAlertThresholds.standard
  #expect(standard.coordinatorUnreachableAfterSeconds == 60)
  #expect(standard.fencedAttemptsCount == 3)
  #expect(standard.fencedAttemptsWindowSeconds == 3_600)
  #expect(standard.cancelRefusedAlertIntervalSeconds == 3_600)
  #expect(standard.prekeyUnpublishedAfterSeconds == 900)
  #expect(standard.prekeyChurnAlertIntervalSeconds == 900)
  #expect(try WorkerAlertThresholds() == standard)
  let unreachable = WorkerAlertThresholds.coordinatorUnreachableAfterRange
  let count = WorkerAlertThresholds.fencedAttemptsCountRange
  let window = WorkerAlertThresholds.fencedAttemptsWindowRange
  for value in [unreachable.lowerBound, unreachable.upperBound] {
    #expect(
      try WorkerAlertThresholds(coordinatorUnreachableAfterSeconds: value).coordinatorUnreachableAfterSeconds
        == value)
  }
  for value in [count.lowerBound, count.upperBound] {
    #expect(try WorkerAlertThresholds(fencedAttemptsCount: value).fencedAttemptsCount == value)
  }
  for value in [window.lowerBound, window.upperBound] {
    #expect(
      try WorkerAlertThresholds(fencedAttemptsWindowSeconds: value).fencedAttemptsWindowSeconds == value)
  }
  for value in [0, -1, unreachable.lowerBound - 1, unreachable.upperBound + 1] {
    #expect(
      throws: WorkerAlertThresholdError(
        name: "coordinator_unreachable_after_seconds", value: value, allowed: unreachable)
    ) { try WorkerAlertThresholds(coordinatorUnreachableAfterSeconds: value) }
  }
  for value in [0, count.upperBound + 1] {
    #expect(throws: WorkerAlertThresholdError(name: "fenced_attempts_count", value: value, allowed: count)) {
      try WorkerAlertThresholds(fencedAttemptsCount: value)
    }
  }
  let cancelInterval = WorkerAlertThresholds.cancelRefusedAlertIntervalRange
  for value in [cancelInterval.lowerBound, cancelInterval.upperBound] {
    #expect(
      try WorkerAlertThresholds(cancelRefusedAlertIntervalSeconds: value).cancelRefusedAlertIntervalSeconds
        == value)
  }
  for value in [0, cancelInterval.lowerBound - 1, cancelInterval.upperBound + 1] {
    #expect(
      throws: WorkerAlertThresholdError(
        name: "cancel_refused_alert_interval_seconds", value: value, allowed: cancelInterval)
    ) { try WorkerAlertThresholds(cancelRefusedAlertIntervalSeconds: value) }
  }
  for value in [0, window.lowerBound - 1, window.upperBound + 1] {
    #expect(
      throws: WorkerAlertThresholdError(name: "fenced_attempts_window_seconds", value: value, allowed: window)
    ) {
      try WorkerAlertThresholds(fencedAttemptsWindowSeconds: value)
    }
  }
}

/// The prekey thresholds take 60 s to a day, both ends included, and a value just outside is refused by name.
@Test(.timeLimit(.minutes(1))) func prekeyAlertThresholdsAreValidated() throws {
  let unpublished = WorkerAlertThresholds.prekeyUnpublishedAfterRange
  let churn = WorkerAlertThresholds.prekeyChurnAlertIntervalRange
  #expect(unpublished == 60...86_400)
  #expect(churn == 60...86_400)
  for value in [unpublished.lowerBound, unpublished.upperBound] {
    #expect(
      try WorkerAlertThresholds(prekeyUnpublishedAfterSeconds: value).prekeyUnpublishedAfterSeconds == value)
  }
  for value in [churn.lowerBound, churn.upperBound] {
    #expect(
      try WorkerAlertThresholds(prekeyChurnAlertIntervalSeconds: value).prekeyChurnAlertIntervalSeconds
        == value)
  }
  for value in [0, -1, unpublished.lowerBound - 1, unpublished.upperBound + 1] {
    #expect(
      throws: WorkerAlertThresholdError(
        name: "prekey_unpublished_after_seconds", value: value, allowed: unpublished)
    ) { try WorkerAlertThresholds(prekeyUnpublishedAfterSeconds: value) }
  }
  for value in [0, -1, churn.lowerBound - 1, churn.upperBound + 1] {
    #expect(
      throws: WorkerAlertThresholdError(
        name: "prekey_churn_alert_interval_seconds", value: value, allowed: churn)
    ) { try WorkerAlertThresholds(prekeyChurnAlertIntervalSeconds: value) }
  }
}

/// Only an accepted heartbeat ends an outage: a coordinator that refuses every heartbeat for good sees the node as
/// suspect all the same, so the outage is raised.
@Test(.timeLimit(.minutes(1))) func heartbeatsRefusedForGoodAreAnOutage() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  for (status, reason) in [(401, "invalid_signature"), (409, "replayed")] {
    let round = Task { try await engine.heartbeat() }
    try await setup.transport.nextHeartbeat().answer(
      .refused(CoordinatorProblem(status: status, reason: reason)))
    try await value(of: round)
    setup.clock.advance(by: .seconds(31))
  }
  await engine.watch()
  #expect(setup.alerts.all == [.coordinatorUnreachable(unansweredSeconds: 62)])
}

/// A node its own roster says is suspended expects its heartbeats refused: that is not an outage.
@Test(.timeLimit(.minutes(1))) func aSuspendedNodeRaisesNoOutage() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let suspended = try setup.fleet.successor(of: setup.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].status = .suspended
    }
  }
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(
      rosters: DeliveredRosters(
        rosters: [suspended.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: suspended))
    ))
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(
    .refused(CoordinatorProblem(status: 403, reason: "signer_not_active")))
  try await value(of: round)
  setup.clock.advance(by: .seconds(3_600))
  await engine.watch()
  #expect(setup.alerts.all.isEmpty)
}

/// A roster entry that expires while the coordinator is out of reach still stops the runs it covers: the watch
/// applies the roster held, not only a heartbeat.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.mac, Fleet.laptop])
func anEntryExpiringDuringAnOutageStopsRuns(expiring: String) async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let running = try await setup.running(on: engine)
  let expires = setup.fleet.clock.unixSeconds + 100
  let expiringRoster = try setup.fleet.successor(of: setup.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == expiring {
      document.identities[index].expires = expires
    }
  }
  try await setup.heartbeatRound(
    engine,
    reply: try setup.reply(
      attempts: [AttemptAnswer(reference: running.reference, status: .started)],
      rosters: DeliveredRosters(
        rosters: [expiringRoster.encoded], rosterVersion: 2,
        checkpoint: try setup.fleet.checkpoint(of: expiringRoster))))
  #expect(try setup.attempt(running.reference)?.phase == .executing)
  setup.fleet.clock.advance(by: 101)
  await engine.watch()
  try await eventually { try setup.attempt(running.reference)?.phase == .finished }
  let results = try setup.database.withConnection { try $0.pendingResults() }
  #expect(
    results.map(\.reason)
      == [expiring == Fleet.mac ? "node_not_active" : "submitter_not_active"])
}
