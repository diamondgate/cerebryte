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
/// next insert would have pruned it, then the clock back where it was and the coordinator's quarantine carried out.
private func excursionAndReset(_ harness: Harness) async throws {
  harness.clock.advance(by: excursion)
  try await harness.queue.sweep()
  try harness.database.withConnection { try $0.execute("DELETE FROM replay_entries") }
  harness.clock.advance(by: -excursion + 1)
  _ = try await harness.queue.dropDatedAhead()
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

@Test(.timeLimit(.minutes(1))) func aHeartbeatAcceptedBeforeAResetIsStaleOnceALaterOneIs() async throws {
  let harness = try Harness(trust: .production)
  let first = try harness.fleet.heartbeat()
  _ = try await harness.queue.heartbeat(first)
  harness.clock.advance(by: 15)
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat())
  harness.clock.advance(by: -15)
  try await excursionAndReset(harness)
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(first) }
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

/// A claim that drew an offer is recorded on its attempt, so a copy gets that offer again while it stands, and none
/// once it has lapsed. Otherwise a copy is taken as a new claim: it may draw an offer the node never sees, which
/// lapses at its timeout, as an offer to a node that stopped waiting does. A claim lives 120 s at most.
@Test(.timeLimit(.minutes(1))) func aClaimAcceptedBeforeAResetGetsTheSameOfferOrNone() async throws {
  let harness = try Harness(trust: .production)
  _ = try await harness.heartbeat(Fleet.mac)
  let empty = try harness.fleet.claim(by: Fleet.mac)
  #expect(try await harness.queue.claim(empty) == .noWork)
  _ = try await harness.submit()
  let claim = try harness.fleet.claim(by: Fleet.mac)
  guard case .offer(let offer) = try await harness.queue.claim(claim) else {
    Issue.record("no offer")
    return
  }
  try await excursionAndReset(harness)
  _ = try await harness.heartbeat(Fleet.mac)
  // The offer lapsed and the job expired at the ahead time: the copy draws nothing.
  #expect(try await harness.queue.claim(claim) == .noWork)
  #expect(try harness.scalar("SELECT count(*) FROM attempts") == 1)
  #expect(offer.attempt == 1)
  // The copy of the claim that drew nothing draws nothing either while no other job waits.
  #expect(try await harness.queue.claim(empty) == .noWork)
}
