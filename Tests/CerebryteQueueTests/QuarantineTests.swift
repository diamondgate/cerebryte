import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// After a reset lowers the coordinator's mark, objects it accepted before its clock ran ahead may be fresh again
// with their replay records pruned (docs/spec/time.md, "Quarantine"). Each type must still refuse a second copy, or
// take it without a second effect, by something other than the replay record. Production trust throughout: under
// development trust the record of each acceptance under the development key refuses a second copy too.

/// How far ahead the coordinator's clock ran: two days, past every object's lifetime and the tolerance.
private let excursion: TimeInterval = 172_800

/// What an excursion and a reset leave: the sweep run at the ahead time, every replay record pruned there as the
/// next insert would have pruned it, then the clock back where it was, the reset applied at that time and the
/// coordinator's quarantine carried out. Returns the time the reset was applied.
@discardableResult
private func excursionAndReset(_ harness: Harness) async throws -> Int64 {
  harness.clock.advance(by: excursion)
  try await harness.queue.sweep()
  try harness.database.withConnection { try $0.execute("DELETE FROM replay_entries") }
  harness.clock.advance(by: -excursion + 1)
  let applied = harness.clock.unixSeconds
  try await harness.applyReset(lowered: Int64(excursion) - 1)
  return applied
}

@Test(.timeLimit(.minutes(1))) func aJobSpecAcceptedBeforeAResetMakesNoSecondJob() async throws {
  let harness = try Harness(trust: .production)
  let spec = try harness.fleet.jobSpec()
  let job = try await harness.submit(spec)
  try await excursionAndReset(harness)
  guard case .existing(let again) = try await harness.queue.submit(spec) else {
    Issue.record("a second job was created")
    return
  }
  #expect(again.jobID == job.jobID)
  #expect(try harness.scalar("SELECT count(*) FROM jobs") == 1)
}

@Test(.timeLimit(.minutes(1))) func aCancelAcceptedBeforeAResetChangesNothingAgain() async throws {
  let harness = try Harness(trust: .production)
  let job = try await harness.submit()
  let cancel = try harness.fleet.cancel(job.jobID)
  _ = try await harness.queue.cancel(cancel, jobID: job.jobID)
  let events = try harness.scalar("SELECT count(*) FROM job_events")
  try await excursionAndReset(harness)
  _ = try? await harness.queue.cancel(cancel, jobID: job.jobID)
  #expect(try harness.scalar("SELECT count(*) FROM job_events") == events)
}

@Test(.timeLimit(.minutes(1))) func aStartAndAResultAcceptedBeforeAResetChangeNothingAgain() async throws {
  let harness = try Harness(trust: .production)
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let start = try harness.fleet.start(offer.jobID, attempt: offer.attempt)
  _ = try await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt)
  let result = try harness.fleet.result(offer.jobID, attempt: offer.attempt, outcome: .succeeded)
  _ = try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt)
  let events = try harness.scalar("SELECT count(*) FROM job_events")
  try await excursionAndReset(harness)
  _ = try? await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt)
  _ = try? await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt)
  #expect(try harness.scalar("SELECT count(*) FROM job_events") == events)
}

/// A heartbeat signed no later than the latest claim or heartbeat the coordinator took from its node before the reset
/// is refused `signed_before_reset`: the node's last one too, which its `issued_at` alone would take again as the
/// next, and the coordinator would act on what it lists. One older than the last is refused as stale first. One
/// signed later is taken.
@Test(.timeLimit(.minutes(1))) func aHeartbeatSignedNoLaterThanItsNodesFloorIsRefused() async throws {
  let harness = try Harness(trust: .production)
  let first = try harness.fleet.heartbeat()
  _ = try await harness.queue.heartbeat(first)
  harness.clock.advance(by: 15)
  let last = try harness.fleet.heartbeat()
  _ = try await harness.queue.heartbeat(last)
  let floor = harness.clock.unixSeconds
  let applied = try await excursionAndReset(harness)
  let sameSecond = try harness.fleet.heartbeat(issuedAt: floor)
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(first) }
  for copy in [last, sameSecond] {
    await expectRejection(.signedBeforeReset) { try await harness.queue.heartbeat(copy) }
  }
  #expect(applied > floor)
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(issuedAt: applied))
}

@Test(.timeLimit(.minutes(1))) func aMetricsReportAcceptedBeforeAResetIsNoNewerThanItself() async throws {
  let harness = try Harness(trust: .production)
  let report = try harness.fleet.nodeMetrics()
  try await harness.queue.reportNodeMetrics(report)
  try await excursionAndReset(harness)
  await expectRejection(.staleReport) { try await harness.queue.reportNodeMetrics(report) }
}

@Test(.timeLimit(.minutes(1))) func aTuningAcceptedBeforeAResetNoLongerChains() async throws {
  let harness = try Harness(trust: .production)
  let tuning = try harness.fleet.tuning()
  _ = try await harness.queue.tune(tuning)
  let events = try harness.scalar("SELECT count(*) FROM scheduling_tunings")
  try await excursionAndReset(harness)
  _ = try? await harness.queue.tune(tuning)
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == events)
}

@Test(.timeLimit(.minutes(1))) func aRosterAndACheckpointAcceptedBeforeAResetChangeNothingAgain() async throws
{
  let harness = try Harness(trust: .production, published: false)
  let fleet = harness.fleet
  _ = try await harness.queue.publishRoster(fleet.roster.encoded)
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  _ = try await harness.queue.publishRoster(second.encoded)
  let checkpoint = try fleet.checkpoint(of: second)
  _ = try await harness.queue.publishCheckpoint(checkpoint)
  try await excursionAndReset(harness)
  #expect(try await harness.queue.publishRoster(second.encoded).adopted == nil)
  _ = try? await harness.queue.publishRoster(fleet.roster.encoded)
  #expect(try harness.scalar("SELECT count(*) FROM rosters") == 2)
  #expect(try await harness.queue.publishCheckpoint(checkpoint).checkpointIssuedAt == Fleet.start)
}

/// A prekey accepted before is the one held, or older than it; one dated ahead of the new time is dropped, so a
/// newer genuine one is held again.
@Test(.timeLimit(.minutes(1))) func aPrekeyAcceptedBeforeAResetIsHeldOnceAndOneDatedAheadIsDropped()
  async throws
{
  let harness = try Harness(trust: .production)
  let fleet = harness.fleet
  let key = try PrekeyPrivateKey()
  let current = try fleet.prekey(for: Fleet.mac, key: key)
  _ = try await harness.queue.publishPrekey(current)
  harness.clock.advance(by: 3_600)
  let ahead = try fleet.prekey(for: Fleet.linux, key: try PrekeyPrivateKey())
  _ = try await harness.queue.publishPrekey(ahead)
  harness.clock.advance(by: -3_600)
  try await excursionAndReset(harness)
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys WHERE node_id = 'linux-1'") == 0)
  let again = try await harness.queue.publishPrekey(current)
  #expect(again.held.encoded == current)
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 1)
  let genuine = try fleet.prekey(for: Fleet.linux, key: try PrekeyPrivateKey())
  #expect(try await harness.queue.publishPrekey(genuine).held.encoded == genuine)
}

/// The authority's enrollment prekey: a copy changes nothing. A token's slot, swept at the ahead time, may open
/// again, but only until the token's own expiry: the authority's ledger, which closed the token once it was used,
/// answers a second request under it `token_used` (CerebryteEnrollmentTests).
@Test(.timeLimit(.minutes(1))) func enrollmentObjectsAcceptedBeforeAResetChangeNothingAgain() async throws {
  let harness = try Harness(trust: .production, published: false)
  let fleet = harness.fleet
  _ = try await harness.queue.publishRoster(fleet.roster.encoded)
  let scene = try EnrollmentScene(fleet: fleet)
  _ = try await harness.queue.publishEnrollmentPrekey(scene.prekeyObject)
  let (bundle, announcement) = try scene.issue()
  let opened = try await harness.queue.openEnrollmentToken(announcement, tokenID: bundle.token.id)
  try await excursionAndReset(harness)
  #expect(try await harness.queue.publishEnrollmentPrekey(scene.prekeyObject).encoded == scene.prekeyObject)
  let reopened = try await harness.queue.openEnrollmentToken(announcement, tokenID: bundle.token.id)
  #expect(reopened.expiresAt == opened.expiresAt)
}

/// A reset held for a node is held once, by its content hash.
@Test(.timeLimit(.minutes(1))) func aClockResetHeldBeforeAResetIsHeldOnce() async throws {
  let harness = try Harness(trust: .production)
  let reset = try harness.fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 3_600)
  #expect(try await harness.queue.holdClockReset(reset, for: Fleet.mac).isNew)
  try await excursionAndReset(harness)
  #expect(try await harness.queue.holdClockReset(reset, for: Fleet.mac).isNew == false)
}

/// A claim signed no later than its node's floor is refused `signed_before_reset`: nothing of its own tells a copy
/// from a new claim, and a copy would draw an offer the node never sees. One signed later draws one.
@Test(.timeLimit(.minutes(1))) func aClaimSignedNoLaterThanItsNodesFloorIsRefused() async throws {
  let harness = try Harness(trust: .production)
  _ = try await harness.heartbeat(Fleet.mac)
  let empty = try harness.fleet.claim(by: Fleet.mac)
  #expect(try await harness.queue.claim(empty) == .noWork)
  let floor = harness.clock.unixSeconds
  let applied = try await excursionAndReset(harness)
  _ = try await harness.heartbeat(Fleet.mac)
  let waiting = try await harness.submit()
  for claim in [empty, try harness.fleet.claim(by: Fleet.mac, issuedAt: floor)] {
    await expectRejection(.signedBeforeReset) { try await harness.queue.claim(claim) }
  }
  let atTheReset = try harness.fleet.claim(by: Fleet.mac, issuedAt: applied)
  guard case .offer(let drawn) = try await harness.queue.claim(atTheReset) else {
    Issue.record("a claim signed at the reset drew no offer")
    return
  }
  #expect(drawn.jobID == waiting.jobID)
}

/// A node whose clock is right, or lags the coordinator's by as much as freshness allows, a heartbeat's 120 s
/// lifetime and the 120 s tolerance, is never refused after a reset: what it signs since is later than anything the
/// coordinator took from it before. It heartbeats and claims all along, and its running attempt carries on.
@Test(.timeLimit(.minutes(1)), arguments: [0, 150, 230] as [Int64])
func aNodeInStepOrLaggingIsNotRefusedAfterAReset(lag: Int64) async throws {
  let harness = try Harness(trust: .production)
  let offer = try await harness.running(on: Fleet.mac)
  let running = [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)]
  let lagging = { () throws -> Data in
    let issuedAt = harness.clock.unixSeconds - lag
    return try harness.fleet.sign(
      .heartbeat,
      body: harness.fleet.encode(
        HeartbeatBody(
          capacity: Fleet.defaultCapacity, running: running,
          clock: harness.fleet.heartbeatClock(.ok, highWater: issuedAt, at: issuedAt))),
      by: Fleet.mac, issuedAt: issuedAt, lifetime: 120)
  }
  harness.clock.advance(by: TimeInterval(lag + 30))
  _ = try await harness.queue.heartbeat(try lagging())
  let applied = harness.clock.unixSeconds
  try await harness.applyReset(lowered: 1)
  while harness.clock.unixSeconds < applied + 240 {
    harness.clock.advance(by: 30)
    _ = try await harness.queue.heartbeat(try lagging())
    let claim = try harness.fleet.sign(
      .jobClaim, body: harness.fleet.encode(ClaimBody(waitSeconds: 0)), by: Fleet.mac,
      issuedAt: harness.clock.unixSeconds - lag, lifetime: 120)
    #expect(try await harness.queue.claim(claim) == .noWork)
    try await harness.queue.sweep()
  }
  let state = try harness.database.withConnection {
    try $0.row("SELECT (SELECT liveness FROM nodes) || ' ' || state FROM attempts", []) { try $0.text(0) }
  }
  #expect(state == "alive running")
}

/// A node the coordinator never heard from before a reset has no floor.
@Test(.timeLimit(.minutes(1))) func aNodeNeverHeardFromBeforeAResetIsNotRefused() async throws {
  let harness = try Harness(trust: .production)
  _ = try await harness.heartbeat(Fleet.mac)
  harness.clock.advance(by: 5)
  try await harness.applyReset(lowered: 1)
  _ = try await harness.queue.heartbeat(
    try harness.fleet.heartbeat(by: Fleet.otherMac, issuedAt: Fleet.start))
  #expect(
    try await harness.queue.claim(try harness.fleet.claim(by: Fleet.otherMac, issuedAt: Fleet.start))
      == .noWork)
}

/// A start is not held to its node's floor: one signed before the reset, for an offer still standing, is taken. An offer
/// standing from before the reset survives the quarantine and may still be started, and the attempt's state refuses
/// a second start.
@Test(.timeLimit(.minutes(1))) func aStartSignedBeforeAResetIsTaken() async throws {
  let harness = try Harness(trust: .production)
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let start = try harness.fleet.start(offer.jobID, attempt: offer.attempt)
  harness.clock.advance(by: 5)
  try await harness.applyReset(lowered: 1)
  _ = try await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt)
  #expect(try harness.scalar("SELECT count(*) FROM attempts WHERE state = 'running'") == 1)
}

// MARK: The coordinator's own times

/// How far ahead the coordinator's clock ran while it took work: a time source that put it and its workers ahead
/// together.
private let ranAhead: TimeInterval = 1_800

/// How far the reset lowered the coordinator's mark: how far it ran ahead, less the second that passed meanwhile.
private let lowered = Int64(ranAhead) - 1

/// Runs the coordinator's clock ahead, does `during` there, then corrects it and carries out the quarantine: what
/// the quarantine moved back.
private func aheadAndReset(_ harness: Harness, during: () async throws -> Void) async throws -> [MovedAhead] {
  harness.clock.advance(by: ranAhead)
  try await during()
  harness.clock.advance(by: -ranAhead + 1)
  return try await harness.applyReset(lowered: lowered)
}

private func liveness(of node: String, _ harness: Harness) throws -> String? {
  try harness.database.withConnection { connection in
    try connection.row("SELECT liveness FROM nodes WHERE node_id = ?1", [.text(node)]) { try $0.text(0) }
  }
}

/// A heartbeat taken at the ahead time counts as taken at the new time, so a node silent since is lost on time.
@Test(.timeLimit(.minutes(1))) func aNodeHeardAtTheAheadTimeIsLostOnTimeAfterTheReset() async throws {
  let harness = try Harness(trust: .production)
  let moved = try await aheadAndReset(harness) { _ = try await harness.heartbeat(Fleet.mac) }
  #expect(moved == [MovedAhead(column: "nodes.last_heartbeat_received_at", count: 1)])
  try await harness.sweep(after: 120)
  #expect(try liveness(of: Fleet.mac, harness) == "suspect")
  try await harness.sweep(after: 61)
  #expect(try liveness(of: Fleet.mac, harness) == "lost")
}

/// An offer placed at the ahead time gets its whole window again from the new time, and lapses at its end. The
/// node, whose heartbeats ran ahead too, sends none until its own reset.
@Test(.timeLimit(.minutes(1))) func anOfferPlacedAtTheAheadTimeLapsesAWindowAfterTheReset() async throws {
  let harness = try Harness(trust: .production)
  _ = try await harness.submit()
  let moved = try await aheadAndReset(harness) { _ = try await harness.offer(to: Fleet.mac) }
  #expect(moved.contains(MovedAhead(column: "attempts.offered_at", count: 1)))
  let now = harness.clock.unixSeconds
  let window = QueuePolicy().offerTimeout
  #expect(try harness.scalar("SELECT offered_at FROM attempts") == now)
  #expect(try harness.scalar("SELECT offer_expires_at FROM attempts") == now + window)
  try await harness.sweep(after: TimeInterval(window))
  #expect(try harness.scalar("SELECT count(*) FROM attempts WHERE state = 'offered'") == 1)
  try await harness.sweep(after: 1)
  #expect(try harness.scalar("SELECT count(*) FROM attempts WHERE state = 'offered'") == 0)
}

/// An attempt started at the ahead time keeps the runtime it has had, its start moved back by as far as the reset
/// lowered the mark, and a job requeued there waits out no back-off dated ahead.
@Test(.timeLimit(.minutes(1))) func anAttemptStartedAheadKeepsItsRuntimeAndAJobRequeuedThereWaitsNoBackOff()
  async throws
{
  let harness = try Harness(trust: .production)
  var started: Int64 = 0
  let moved = try await aheadAndReset(harness) {
    _ = try await harness.running(on: Fleet.mac)
    started = try harness.scalar("SELECT started_at FROM attempts WHERE state = 'running'")
    _ = try await harness.running(on: Fleet.linux)
    // Linux falls silent there: its attempt is lost, and its job requeued behind a back-off.
    for _ in 0..<13 {
      harness.clock.advance(by: 15)
      _ = try await harness.heartbeat(Fleet.mac, running: try runningAttempts(of: Fleet.mac, harness))
      try await harness.queue.sweep()
    }
  }
  let now = SQLiteValue.integer(harness.clock.unixSeconds)
  #expect(try harness.scalar("SELECT started_at FROM attempts WHERE state = 'running'") == started - lowered)
  #expect(
    try harness.scalar("SELECT count(*) FROM jobs WHERE state = 'queued' AND not_before = ?1", [now]) == 1)
  #expect(moved.contains(MovedAhead(column: "attempts.started_at", count: 1)))
  #expect(moved.contains(MovedAhead(column: "jobs.submitted_at", count: 2)))
  #expect(moved.contains(MovedAhead(column: "jobs.not_before", count: 2)))
  // The Mac claimed at the ahead time, so it claims again only once its clock passes that; a node that did not run
  // ahead is offered a requeued job at once.
  await expectRejection(.signedBeforeReset) { try await harness.claim(Fleet.mac) }
  _ = try await harness.offer(to: Fleet.otherMac)
}

private func runningAttempts(of node: String, _ harness: Harness) throws -> [AttemptReference] {
  try harness.database.withConnection { connection in
    try connection.rows(
      "SELECT job_id, number FROM attempts WHERE node_id = ?1 AND state = 'running'", [.text(node)]
    ) { AttemptReference(jobID: try $0.blob(0).lowercaseHex, attempt: try $0.integer(1)) }
  }
}

/// A coordinator started while its clock was ahead counts node silence from no earlier than its start. After the
/// reset that start is the new time, so a node silent since is lost on time.
@Test(.timeLimit(.minutes(1))) func aCoordinatorStartedAheadTakesASilentNodeForLostAfterTheReset()
  async throws
{
  let harness = try Harness(trust: .production)
  _ = try await harness.heartbeat(Fleet.mac)
  harness.clock.advance(by: ranAhead)
  let restarted = JobQueue(
    database: harness.database, roster: harness.roster, clock: harness.fleet.clock, sleeper: harness.sleeper,
    metrics: .forTests())
  harness.clock.advance(by: -ranAhead + 1)
  _ = try await restarted.quarantineDatedAhead(
    after: coordinatorReset(lowered: lowered, appliedAt: harness.clock.unixSeconds))
  harness.clock.advance(by: 181)
  try await restarted.sweep()
  #expect(try liveness(of: Fleet.mac, harness) == "lost")
}

/// What the coordinator holds in memory of its own times: a node's report taken, and since when an alive node has
/// had no prekey, which raises `node_without_prekey` a window after the new time.
@Test(.timeLimit(.minutes(1))) func timesHeldInMemoryCountFromTheNewTime() async throws {
  let harness = try Harness(trust: .production, nodeWithoutPrekeyAfter: 30)
  _ = try await aheadAndReset(harness) {
    _ = try await harness.heartbeat(Fleet.mac)
    try await harness.queue.reportNodeMetrics(try harness.fleet.nodeMetrics())
    try await harness.queue.sweep()
  }
  #expect(harness.queue.nodeReports().map(\.receivedAt) == [harness.clock.unixSeconds])
  try await harness.sweep(after: 29)
  #expect(!harness.alerts.everything.contains { if case .nodeWithoutPrekey = $0 { true } else { false } })
  try await harness.sweep(after: 1)
  #expect(harness.alerts.everything.contains { if case .nodeWithoutPrekey = $0 { true } else { false } })
}

/// A start moved back never lands after the new time, whatever the reset lowered the mark by, and the quarantine
/// carried out again moves it no further.
@Test(.timeLimit(.minutes(1))) func anAttemptStartedAheadNeverStartsAfterTheNewTime() async throws {
  let harness = try Harness(trust: .production)
  harness.clock.advance(by: ranAhead)
  _ = try await harness.running(on: Fleet.mac)
  harness.clock.advance(by: -ranAhead + 1)
  let now = harness.clock.unixSeconds
  try await harness.applyReset(lowered: 60)
  #expect(try harness.scalar("SELECT started_at FROM attempts WHERE state = 'running'") == now)
  harness.clock.advance(by: 5)
  let again = try await harness.queue.quarantineDatedAhead(after: harness.latestReset.current).moved
  #expect(!again.contains { $0.column == "attempts.started_at" })
  #expect(try harness.scalar("SELECT started_at FROM attempts WHERE state = 'running'") == now)
}
