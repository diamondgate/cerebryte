import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

// The worker makes its prekeys, keeps their private halves in owner-only files, publishes them, rotates them and
// deletes them (docs/spec/worker.md, "Prekeys").

extension ScriptedTransport {
  /// The next prekey publication.
  func nextPublication() async throws -> ScriptedRequest {
    try await next {
      if case .publishPrekey = $0 { return true }
      return false
    }
  }

  var hasPendingPublication: Bool {
    hasPending {
      if case .publishPrekey = $0 { return true }
      return false
    }
  }
}

/// A worker setup whose state directory holds no prekey yet.
private func setupWithoutPrekey() throws -> EngineSetup { try EngineSetup(installPrekey: false) }

/// Checks `object` as a submitter would, against the fleet's roster `roster`.
private func verified(_ object: Data, by fleet: Fleet, under roster: VerifiedRoster? = nil) throws
  -> VerifiedPrekey
{
  try PrekeyVerifier(
    roster: roster ?? fleet.roster, highestEpochSeen: (roster ?? fleet.roster).document.epoch,
    clock: fleet.clock
  ).check(object)
}

@Test(.timeLimit(.minutes(1))) func aWorkerMakesAPrekeyOnceItHoldsARosterAndPublishesIt() async throws {
  let setup = try setupWithoutPrekey()
  let engine = try setup.engine()
  #expect(await engine.prekeysHeld == 0)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let publication = try await setup.transport.nextPublication()
  let prekey = try verified(publication.request.object, by: setup.fleet)
  #expect(prekey.node == Fleet.mac)
  #expect(prekey.expiresAt - prekey.issuedAt == PrekeyVerifier.maximumLifetime)
  #expect(await engine.currentPrekey?.id == prekey.prekeyID)
  // Kept before it is published: an owner-only file in an owner-only directory, named by its id.
  let path = setup.prekeyFiles.path(of: prekey.prekeyID)
  #expect(try setup.stateDirectory.mode(of: setup.prekeyFiles.directory) == 0o700)
  #expect(try setup.stateDirectory.mode(of: path) == 0o600)
  #expect(setup.log.entries("prekey_created").count == 1)

  publication.answer(.prekeyHeld(prekey.prekeyID))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
  #expect(
    try setup.database.withConnection { try $0.events() }.filter { $0.event == .prekeyPublished }.map(
      \.reason)
      == [prekey.prekeyID.uuidString.lowercased()])
  // The next reply names it: nothing more is sent.
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: prekey.prekeyID))
  #expect(!setup.transport.hasPendingPublication)
  #expect(await engine.prekeysHeld == 1)
}

/// A worker with no roster has nothing to sign a prekey under.
@Test(.timeLimit(.minutes(1))) func aWorkerWithoutARosterMakesNoPrekey() async throws {
  let setup = try setupWithoutPrekey()
  let engine = try setup.engine()
  try await engine.maintainPrekeys()
  #expect(await engine.prekeysHeld == 0)
  #expect(!setup.transport.hasPending)
}

@Test(.timeLimit(.minutes(1))) func aPrekeyIsPublishedAgainWhenTheCoordinatorHoldsAnotherOrNone() async throws
{
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let stored = try #require(await engine.currentPrekey)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let publication = try await setup.transport.nextPublication()
  // The same bytes as kept: the coordinator lost it, as after a restore.
  #expect(publication.request.object == stored.object)
  publication.answer(.prekeyHeld(stored.id))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
}

/// A publication held back for a roster past the bound sends the same bytes again under the back-off, and is
/// published once the coordinator holds it.
@Test(.timeLimit(.minutes(1))) func aPublicationHeldBackIsSentAgain() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let stored = try #require(await engine.currentPrekey)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let first = try await setup.transport.nextPublication()
  first.answer(.heldBack)
  try await setup.advanceSleeper(by: .seconds(60))
  let again = try await setup.transport.nextPublication()
  #expect(again.request.object == first.request.object)
  again.answer(.prekeyHeld(stored.id))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
}

/// A retryable refusal sends the same bytes again under the back-off; a definitive one is logged, and the prekey is
/// not sent again under the same roster.
@Test(.timeLimit(.minutes(1))) func aRefusedPublicationIsRetriedOnlyWhenRetryable() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let first = try await setup.transport.nextPublication()
  first.answer(.refused(CoordinatorProblem(status: 409, reason: "roster_changed")))
  try await setup.advanceSleeper(by: .seconds(60))
  let again = try await setup.transport.nextPublication()
  #expect(again.request.object == first.request.object)
  again.answer(.refused(CoordinatorProblem(status: 403, reason: "signer_not_active")))
  try await eventually { setup.log.entries("prekey_publish_refused").count == 1 }
  #expect(setup.log.entries("prekey_publish_refused").first?.metadata["reason"] == "signer_not_active")
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: .some(nil)))
  #expect(!setup.transport.hasPendingPublication)
}

@Test(.timeLimit(.minutes(1))) func aPrekeyIsReplacedEvery24Hours() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  setup.fleet.clock.advance(by: 86_399)
  let checkpoint = try setup.fleet.checkpoint(of: setup.fleet.roster)
  let fresh = DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: checkpoint)
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: fresh))
  #expect(await engine.currentPrekey?.id == setup.prekeyID)
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: fresh))
  let publication = try await setup.transport.nextPublication()
  let rotated = try verified(publication.request.object, by: setup.fleet)
  #expect(rotated.issuedAt == Fleet.start + 86_400)
  #expect(await engine.currentPrekey?.id == rotated.prekeyID)
  // The previous one is kept: jobs sealed to it may still come.
  #expect(await engine.prekeysHeld == 2)
  publication.answer(.prekeyHeld(rotated.prekeyID))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
  // A reply naming the previous one, as from a coordinator put back from a snapshot, sends the current one again.
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: fresh, prekeyID: setup.prekeyID))
  let again = try await setup.transport.nextPublication()
  #expect(again.request.object == publication.request.object)
  again.answer(.prekeyHeld(rotated.prekeyID))
  #expect(await engine.prekeysHeld == 2)
}

/// A roster that raises the epoch makes every published prekey stale: a new one is made and published at once.
@Test(.timeLimit(.minutes(1))) func aRosterRaisingTheEpochMakesANewPrekey() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let raised = try setup.fleet.successor(of: setup.fleet.roster) { $0.epoch = 2 }
  let delivered = DeliveredRosters(
    rosters: [raised.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: raised))
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: delivered))
  let publication = try await setup.transport.nextPublication()
  let renewed = try verified(publication.request.object, by: setup.fleet, under: raised)
  #expect(try SignedObject(parsing: publication.request.object).header.epoch == 2)
  #expect(await engine.currentPrekey?.id == renewed.prekeyID)
  publication.answer(.prekeyHeld(renewed.prekeyID))
}

/// The coordinator holds a prekey of this node's that the worker does not, as when its state directory was put back
/// from a copy: the worker makes a newer one rather than publish one the coordinator would not take.
@Test(.timeLimit(.minutes(1))) func aPrekeyTheWorkerDoesNotHoldIsReplaced() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let unknown = try #require(UUID(uuidString: "00000000-0000-4000-8000-0000000000aa"))
  // A second on, so the new prekey is the newer whatever its id.
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: unknown))
  let publication = try await setup.transport.nextPublication()
  let replacement = try verified(publication.request.object, by: setup.fleet)
  #expect(replacement.prekeyID != setup.prekeyID)
  publication.answer(.prekeyHeld(replacement.prekeyID))
}

/// The `prekey_churn` alerts raised so far.
private func churn(in setup: EngineSetup) -> [WorkerAlert] {
  setup.alerts.all.filter { if case .prekeyChurn = $0 { true } else { false } }
}

/// Answers the next publication, as the coordinator holding what was sent, and waits until it is logged.
private func acceptNextPublication(in setup: EngineSetup, published: Int) async throws -> VerifiedPrekey {
  let publication = try await setup.transport.nextPublication()
  let prekey = try verified(publication.request.object, by: setup.fleet)
  publication.answer(.prekeyHeld(prekey.prekeyID))
  try await eventually { setup.log.entries("prekey_published").count == published }
  return prekey
}

/// A coordinator that forgets the prekey, as by a restore or on purpose, gets it published again each time, but the
/// event log records a publication only when the prekey held changes, so it cannot be made to grow without bound.
@Test(.timeLimit(.minutes(1))) func aPrekeyPublishedAgainIsRecordedOnce() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  for published in 1...3 {
    try await setup.transport.nextPublication().answer(.prekeyHeld(setup.prekeyID))
    try await eventually { setup.log.entries("prekey_published").count == published }
    try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: .some(nil)))
  }
  let recorded = try setup.database.withConnection { try $0.events() }.filter { $0.event == .prekeyPublished }
  #expect(recorded.map(\.reason) == [setup.prekeyID.uuidString.lowercased()])
}

/// A coordinator naming prekey ids the worker does not hold gets a new prekey once per id and at most once per
/// 15 minutes; naming them faster gets the current prekey published again, and the churn raised once per 15 minutes.
@Test(.timeLimit(.minutes(1))) func unknownPrekeyIDsAreAnsweredAtMostOncePer15Minutes() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  setup.fleet.clock.advance(by: 1)
  let first = UUID()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: first))
  let replacement = try await acceptNextPublication(in: setup, published: 1)
  #expect(replacement.prekeyID != setup.prekeyID)
  #expect(setup.log.entries("unknown_prekey_named").count == 1)
  var unknown: [UUID] = []
  for round in 0..<10 {
    unknown.append(UUID())
    try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: unknown[round]))
    #expect(try await acceptNextPublication(in: setup, published: round + 2).prekeyID == replacement.prekeyID)
  }
  #expect(await engine.prekeysHeld == 2)
  #expect(churn(in: setup) == [.prekeyChurn(coordinatorPrekeyID: unknown[0], reason: "rate_limited")])
  // 15 minutes on, one more: a new id gets a new prekey; one answered before never does again.
  setup.clock.advance(by: .seconds(900))
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: first))
  _ = try await acceptNextPublication(in: setup, published: 12)
  #expect(await engine.prekeysHeld == 2)
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: unknown[9]))
  #expect(try await acceptNextPublication(in: setup, published: 13).prekeyID != replacement.prekeyID)
  #expect(await engine.prekeysHeld == 3)
}

/// Churn is raised on its own interval and unknown ids answered on theirs: with the churn interval longer, a second
/// alert waits for it while a new id is answered at the replacement interval.
@Test(.timeLimit(.minutes(1))) func churnAlertsAndReplacementsFollowTheirOwnIntervals() async throws {
  let setup = try EngineSetup(
    alertThresholds: try WorkerAlertThresholds(prekeyChurnAlertIntervalSeconds: 3_600),
    limits: try WorkerLimits(unknownPrekeyReplacementIntervalSeconds: 600))
  let engine = try setup.engine()
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: UUID()))
  _ = try await acceptNextPublication(in: setup, published: 1)
  // Named again within the replacement interval: refused, and the churn raised.
  let early = UUID()
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: early))
  _ = try await acceptNextPublication(in: setup, published: 2)
  #expect(churn(in: setup) == [.prekeyChurn(coordinatorPrekeyID: early, reason: "rate_limited")])
  // 600 s on: replaced again, as the replacement interval says, though the churn interval is not over.
  setup.clock.advance(by: .seconds(600))
  setup.fleet.clock.advance(by: 1)
  let later = UUID()
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: later))
  _ = try await acceptNextPublication(in: setup, published: 3)
  #expect(await engine.prekeysHeld == 3)
  #expect(setup.log.entries("unknown_prekey_named").count == 2)
  // Refused again, and the churn is not raised before its own 3600 s, which began with the first alert.
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: UUID()))
  _ = try await acceptNextPublication(in: setup, published: 4)
  #expect(churn(in: setup).count == 1)
  setup.clock.advance(by: .seconds(3_000))
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: UUID()))
  _ = try await acceptNextPublication(in: setup, published: 5)
  #expect(churn(in: setup).count == 1)
  setup.clock.advance(by: .seconds(1))
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: UUID()))
  _ = try await acceptNextPublication(in: setup, published: 6)
  #expect(churn(in: setup).count == 2)
}

/// No new prekey is made for an unknown id once the worker holds eight.
@Test(.timeLimit(.minutes(1))) func unknownPrekeyIDsMakeNoMoreThanEightPrekeys() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  for round in 1...8 {
    setup.clock.advance(by: .seconds(900))
    setup.fleet.clock.advance(by: 1)
    try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: UUID()))
    _ = try await acceptNextPublication(in: setup, published: round)
  }
  #expect(await engine.prekeysHeld == WorkerEngine.maximumPrekeysForStrangers)
  let refused = try #require(
    setup.log.entries("unknown_prekey_named").count == 7 ? churn(in: setup).first : nil)
  guard case .prekeyChurn(_, let reason) = refused else { return }
  #expect(reason == "too_many_prekeys")
}

/// A publication refused for its time window is sent again once the coordinator takes a request's time, not left
/// unsent until the next roster.
@Test(.timeLimit(.minutes(1))) func aPublicationRefusedForItsTimeIsSentAgainOnceClocksAgree() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let first = try await setup.transport.nextPublication()
  first.answer(.refused(CoordinatorProblem(status: 400, reason: "not_yet_valid")))
  try await eventually { setup.log.entries("prekey_publish_refused").count == 1 }
  #expect(!setup.transport.hasPendingPublication)
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: .some(nil)))
  let again = try await setup.transport.nextPublication()
  #expect(again.request.object == first.request.object)
  again.answer(.prekeyHeld(setup.prekeyID))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
}

/// A publication refused for its time raises `clock_skew_suspected` once until a publication is accepted, though
/// the heartbeats in between are accepted: they do not end the episode, since it is the prekey's time that is
/// refused.
@Test(.timeLimit(.minutes(1))) func aPublicationRefusedForItsTimeRaisesClockSkewOncePerEpisode() async throws
{
  let setup = try EngineSetup()
  let engine = try setup.engine()
  func skew() -> [WorkerAlert] {
    setup.alerts.all.filter { if case .clockSkewSuspected = $0 { true } else { false } }
  }
  func refuseNextPublication(_ refused: Int) async throws {
    try await setup.transport.nextPublication().answer(
      .refused(CoordinatorProblem(status: 400, reason: "not_yet_valid")))
    try await eventually { setup.log.entries("prekey_publish_refused").count == refused }
  }
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  for refused in 1...3 {
    try await refuseNextPublication(refused)
    try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: .some(nil)))
  }
  #expect(skew() == [.clockSkewSuspected(reason: "not_yet_valid")])
  // A heartbeat refused for its time meanwhile is the same skew: not raised again.
  let refusedRound = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(
    .refused(CoordinatorProblem(status: 400, reason: "expired")))
  try await value(of: refusedRound)
  #expect(skew().count == 1)
  try await setup.transport.nextPublication().answer(.prekeyHeld(setup.prekeyID))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: .some(nil)))
  try await refuseNextPublication(4)
  #expect(skew().count == 2)
}

/// A publication refused for its time while a heartbeat's clock-skew episode lasts is the same skew: raised once.
@Test(.timeLimit(.minutes(1))) func aPublicationRefusedForItsTimeDuringAHeartbeatsEpisodeRaisesNothingMore()
  async throws
{
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  await engine.coordinatorHolds(nil)
  let round = Task { try await engine.heartbeat() }
  try await setup.transport.nextHeartbeat().answer(
    .refused(CoordinatorProblem(status: 400, reason: "not_yet_valid")))
  try await value(of: round)
  try await setup.transport.nextPublication().answer(
    .refused(CoordinatorProblem(status: 400, reason: "expired")))
  try await eventually { setup.log.entries("prekey_publish_refused").count == 1 }
  #expect(setup.alerts.all.filter { if case .clockSkewSuspected = $0 { true } else { false } }.count == 1)
}

/// A worker whose only prekey was issued `seconds` ahead of its clock: as one made while the clock ran ahead, the
/// mark since lowered by a reset. The worker's clock no longer goes back once it has shown a time.
private func setupHoldingAPrekeyIssued(aheadBy seconds: Int64) throws -> EngineSetup {
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  _ = try PrekeyFiles(stateDirectory: directory.path).store(
    key: try Fleet.prekeyKey(for: Fleet.mac),
    object: try fleet.publishedPrekey(for: Fleet.mac, issuedAt: Fleet.start + seconds), nodeID: Fleet.mac)
  return try EngineSetup(fleet, stateDirectory: directory)
}

/// A prekey issued beyond the clock tolerance ahead of the worker's clock is not current: no submitter could seal
/// to it yet, so a new one is made.
@Test(.timeLimit(.minutes(1)), arguments: [Int64(120), 121])
func aPrekeyIssuedAheadOfTheClockIsReplaced(secondsAhead: Int64) async throws {
  let setup = try setupHoldingAPrekeyIssued(aheadBy: secondsAhead)
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  guard secondsAhead > SignedObjectVerifier.clockTolerance else {
    #expect(await engine.currentPrekey?.id == setup.prekeyID)
    return
  }
  let replacement = try await acceptNextPublication(in: setup, published: 1)
  #expect(replacement.prekeyID != setup.prekeyID)
  #expect(replacement.issuedAt == Fleet.start)
  #expect(await engine.currentPrekey?.id == replacement.prekeyID)
}

// MARK: - Deletion

/// Kept until more than 86 640 s have passed since its expiry: a spec sealed to it is taken at that second still.
@Test(.timeLimit(.minutes(1))) func aPrekeyIsDeletedMoreThan86640SecondsAfterItsExpiry() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let path = setup.prekeyFiles.path(of: setup.prekeyID)
  setup.fleet.clock.advance(by: TimeInterval(PrekeyVerifier.maximumLifetime + 86_640))
  await engine.watch()
  #expect(FileManager.default.fileExists(atPath: path))
  #expect(await engine.prekeysHeld == 1)
  setup.fleet.clock.advance(by: 1)
  await engine.watch()
  #expect(!FileManager.default.fileExists(atPath: path))
  #expect(await engine.prekeysHeld == 0)
  #expect(setup.log.entries("prekey_deleted").count == 1)
  #expect(
    try setup.database.withConnection { try $0.events() }.filter { $0.event == .prekeyDeleted }.map(\.reason)
      == [setup.prekeyID.uuidString.lowercased()])
}

// MARK: - Alerts

/// No valid prekey held by the coordinator for 15 minutes raises `prekey_unpublished`, once per episode.
@Test(.timeLimit(.minutes(1))) func anUnpublishedPrekeyIsRaisedAfter15Minutes() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  func raised() -> [WorkerAlert] {
    setup.alerts.all.filter { if case .prekeyUnpublished = $0 { true } else { false } }
  }
  setup.clock.advance(by: .seconds(899))
  await engine.watch()
  #expect(raised().isEmpty)
  setup.clock.advance(by: .seconds(1))
  await engine.watch()
  #expect(raised() == [.prekeyUnpublished(unpublishedSeconds: 900)])
  await engine.watch()
  #expect(raised().count == 1)
  // Published: the episode ends; losing it again starts another.
  await engine.coordinatorHolds(setup.prekeyID)
  await engine.watch()
  await engine.coordinatorHolds(nil)
  await engine.watch()
  setup.clock.advance(by: .seconds(900))
  await engine.watch()
  #expect(raised().count == 2)
}

/// `prekey_unpublished` is raised once the coordinator has held no valid prekey for the configured time, not for 900 s.
@Test(.timeLimit(.minutes(1)), arguments: [60, 3_600] as [Int64])
func anUnpublishedPrekeyIsRaisedAfterTheConfiguredTime(seconds: Int64) async throws {
  let setup = try EngineSetup(
    alertThresholds: try WorkerAlertThresholds(prekeyUnpublishedAfterSeconds: seconds))
  let engine = try setup.engine()
  setup.clock.advance(by: .seconds(seconds - 1))
  await engine.watch()
  #expect(!setup.alerts.all.contains { if case .prekeyUnpublished = $0 { true } else { false } })
  setup.clock.advance(by: .seconds(1))
  await engine.watch()
  #expect(
    setup.alerts.all.filter { if case .prekeyUnpublished = $0 { true } else { false } }
      == [.prekeyUnpublished(unpublishedSeconds: seconds)])
}

/// What counts is whether the coordinator holds a valid prekey of this node, not whether it holds the newest.
@Test(.timeLimit(.minutes(1))) func aCoordinatorHoldingAnOlderValidPrekeyRaisesNothing() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  setup.fleet.clock.advance(by: 86_400)
  let fresh = DeliveredRosters(
    rosters: [], rosterVersion: 1, checkpoint: try setup.fleet.checkpoint(of: setup.fleet.roster))
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: fresh))
  #expect(await engine.currentPrekey?.id != setup.prekeyID)
  await engine.coordinatorHolds(setup.prekeyID)
  setup.clock.advance(by: .seconds(900))
  await engine.watch()
  #expect(!setup.alerts.all.contains { if case .prekeyUnpublished = $0 { true } else { false } })
  await engine.coordinatorHolds(UUID())
  await engine.watch()
  setup.clock.advance(by: .seconds(900))
  await engine.watch()
  #expect(setup.alerts.all.contains { if case .prekeyUnpublished = $0 { true } else { false } })
}

/// A prekey of this node the coordinator holds counts only inside its validity: past its expiry, or issued beyond
/// the clock tolerance ahead of the worker's clock, it is as good as none.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aCoordinatorHoldingAnInvalidPrekeyIsRaised(issuedAhead: Bool) async throws {
  let setup = try issuedAhead ? setupHoldingAPrekeyIssued(aheadBy: 121) : EngineSetup()
  let engine = try setup.engine()
  await engine.coordinatorHolds(setup.prekeyID)
  if !issuedAhead { setup.fleet.clock.advance(by: TimeInterval(PrekeyVerifier.maximumLifetime)) }
  await engine.watch()
  setup.clock.advance(by: .seconds(900))
  await engine.watch()
  #expect(setup.alerts.all.contains { if case .prekeyUnpublished = $0 { true } else { false } })
}

// MARK: - Files

@Test(.timeLimit(.minutes(1))) func aRestartedWorkerHoldsItsPrekeysAgain() async throws {
  let setup = try EngineSetup()
  let first = try setup.engine()
  let held = try #require(await first.currentPrekey)
  let restarted = try setup.engine()
  let again = try #require(await restarted.currentPrekey)
  #expect(again.id == held.id)
  #expect(again.object == held.object)
  #expect(again.key.publicKeyRepresentation == held.key.publicKeyRepresentation)
}

/// A file named as a prekey that is not one this node wrote stops the worker from starting; one a crash left half
/// written is removed.
@Test(.timeLimit(.minutes(1))) func aDamagedPrekeyFileStopsTheWorker() throws {
  let setup = try EngineSetup()
  let path = setup.prekeyFiles.path(of: setup.prekeyID)
  var contents = try Data(contentsOf: URL(fileURLWithPath: path))
  contents[PrekeyFiles.tag.count] ^= 0x01
  try FileManager.default.removeItem(atPath: path)
  #expect(
    FileManager.default.createFile(atPath: path, contents: contents, attributes: [.posixPermissions: 0o600]))
  #expect(throws: WorkerStartupError.prekeys(.malformed(path: path))) { try setup.engine() }

  // Another node's prekey under this node's name is refused too.
  try FileManager.default.removeItem(atPath: path)
  let other = try setup.fleet.publishedPrekey(for: Fleet.otherMac, uniqueID: setup.prekeyID)
  #expect(
    FileManager.default.createFile(
      atPath: path,
      contents: PrekeyFiles.tag + (try Fleet.prekeyKey(for: Fleet.otherMac)).representation + other,
      attributes: [.posixPermissions: 0o600]))
  #expect(throws: WorkerStartupError.prekeys(.malformed(path: path))) { try setup.engine() }

  // This node's own prekey under another prekey's name is refused: it would never be deleted by its own name.
  try FileManager.default.removeItem(atPath: path)
  let renamed = setup.prekeyFiles.path(of: UUID())
  let own = try setup.fleet.publishedPrekey(for: Fleet.mac, uniqueID: setup.prekeyID)
  #expect(
    FileManager.default.createFile(
      atPath: renamed,
      contents: PrekeyFiles.tag + (try Fleet.prekeyKey(for: Fleet.mac)).representation + own,
      attributes: [.posixPermissions: 0o600]))
  #expect(throws: WorkerStartupError.prekeys(.malformed(path: renamed))) { try setup.engine() }
}

/// The recoveries docs/operations.md gives: a damaged file moved out of the state directory, or a restore without
/// `prekeys/`. The worker starts, refuses a job sealed to the prekey it lost as `prekey_not_held`, and makes and
/// publishes a new prekey.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aWorkerStartsWithoutALostPrekeyAndMakesANewOne(restoredWithoutPrekeys: Bool) async throws {
  let setup = try EngineSetup()
  let path = setup.prekeyFiles.path(of: setup.prekeyID)
  #expect(truncate(path, 8) == 0)
  #expect(throws: WorkerStartupError.prekeys(.malformed(path: path))) { try setup.engine() }
  let aside = try TemporaryDirectory()
  if restoredWithoutPrekeys {
    try FileManager.default.removeItem(atPath: setup.prekeyFiles.directory)
  } else {
    try FileManager.default.moveItem(atPath: path, toPath: "\(aside.path)/damaged")
  }
  let engine = try await setup.readyEngine()
  let sealedToTheLostPrekey = try setup.fleet.offer(try setup.fleet.diagnosticSpec())
  #expect(try await engine.admit(sealedToTheLostPrekey) == .refused("prekey_not_held"))
  let made = try await acceptNextPublication(in: setup, published: 1)
  #expect(made.prekeyID != setup.prekeyID)
  #expect(await engine.currentPrekey?.id == made.prekeyID)
}

@Test(.timeLimit(.minutes(1))) func aPrekeyFileOpenToOthersStopsTheWorker() throws {
  let setup = try EngineSetup()
  let path = setup.prekeyFiles.path(of: setup.prekeyID)
  #expect(chmod(path, 0o644) == 0)
  #expect(throws: WorkerStartupError.prekeys(.storage(.insecurePermissions(path: path)))) {
    try setup.engine()
  }
}

@Test(.timeLimit(.minutes(1))) func aHalfWrittenPrekeyFileIsRemoved() throws {
  let setup = try EngineSetup()
  let leftover = "\(setup.prekeyFiles.directory)/.\(UUID().uuidString.lowercased()).\(UUID().uuidString).tmp"
  #expect(
    FileManager.default.createFile(
      atPath: leftover, contents: Data([1]), attributes: [.posixPermissions: 0o600]))
  _ = try setup.engine()
  #expect(!FileManager.default.fileExists(atPath: leftover))
}
