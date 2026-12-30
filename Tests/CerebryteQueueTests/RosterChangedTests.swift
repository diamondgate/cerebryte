import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A signed request is checked against the roster held when it arrives, outside the queue, and applied inside it
// (docs/spec/job-queue.md, "What the coordinator checks"). A roster adopted in between refuses it unspent, as
// `roster_changed`, and the same bytes sent again are checked under the roster held then.

extension Harness {
  /// `object` checked as the queue checks a request before applying it, against the roster held now.
  func checked<Body: Codable & Sendable>(
    _ object: Data, as type: ObjectType, from kinds: Set<IdentityKind> = [.node], body: Body.Type,
    audience: String? = nil, maximumLifetimes: [ObjectType: Int64] = JobObjects.maximumLifetimes
  ) throws -> CheckedRequest<Body> {
    try RequestGate(roster: roster, clock: clock, replayStore: SQLiteReplayStore(database: database))
      .check(
        object, as: type, from: kinds, body: body, audience: audience, maximumLifetimes: maximumLifetimes)
  }

  /// Holds the successor of the current roster, with `change` applied, as adopting it would.
  func landNextRoster(_ change: (inout RosterDocument) -> Void = { _ in }) throws {
    let current = try #require(roster.current)
    roster.replace(
      with: RosterHolder.Trust(
        roster: try fleet.successor(of: current.roster, change), highestEpochSeen: current.highestEpochSeen))
  }

  /// Every row a signed request can add or change, in a stable order, so a test can tell a refusal changed
  /// nothing.
  func requestRows() throws -> [String] {
    try database.withConnection { connection in
      try connection.rows(
        """
        SELECT 'job ' || hex(job_id) || ' ' || state || ' ' || state_reason || ' ' || not_before || ' '
          || infrastructure_retries || ' ' || quote(cancel_object) FROM jobs
        UNION ALL SELECT 'event ' || hex(job_id) || ' ' || sequence || ' ' || reason FROM job_events
        UNION ALL SELECT 'attempt ' || hex(job_id) || ' ' || number || ' ' || state || ' ' || quote(started_at)
          || ' ' || quote(ended_at) || ' ' || quote(end_reason) || ' ' || quote(result_object) FROM attempts
        UNION ALL SELECT 'node ' || node_id || ' ' || last_heartbeat_issued_at || ' '
          || last_heartbeat_received_at || ' ' || memory_bytes || ' ' || liveness FROM nodes
        UNION ALL SELECT 'node event ' || node_id || ' ' || hex(job_id) || ' ' || attempt || ' ' || reason
          FROM node_events
        UNION ALL SELECT 'refusal ' || hex(job_id) || ' ' || node_id FROM job_refusals
        UNION ALL SELECT 'replay ' || hex(signer) || ' ' || hex(unique_id) FROM replay_entries
        UNION ALL SELECT 'development ' || signer || ' ' || hex(unique_id) FROM development_key_acceptances
        UNION ALL SELECT 'policy ' || sequence FROM scheduling_policy_events
        ORDER BY 1
        """
      ) { try $0.text(0) }
    }
  }
}

private func grant(_ permission: String) -> Grant {
  Grant(permission: permission, scope: GrantScope(), condition: .none)
}

private func submission(_ object: Data, in harness: Harness) throws -> CheckedRequest<JobSpecBody> {
  try harness.checked(object, as: .jobSpec, from: JobObjects.submitterKinds, body: JobSpecBody.self)
}

// MARK: - Refused unspent, then accepted when sent again

@Test(.timeLimit(.minutes(1))) func aSubmissionCheckedUnderAnOlderRosterIsRefusedUnspent() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec()
  let request = try submission(spec, in: harness)
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await harness.queue.submit(request, schedule: try request.body.validated(), recipients: [])
  }
  #expect(try harness.requestRows() == before)
  let job = try await harness.submit(spec)
  // A repeat is refused too: it is answered only under the roster it was checked against.
  let repeated = try submission(spec, in: harness)
  #expect(repeated.isRepeat)
  let rows = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 2, current: 3)) {
    try await harness.queue.submit(repeated, schedule: try repeated.body.validated(), recipients: [])
  }
  #expect(try harness.requestRows() == rows)
  #expect(
    harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal) == [["object_type": "job-spec"]: 2])
  guard case .existing(let existing) = try await harness.queue.submit(spec) else {
    Issue.record("the repeat sent again was not answered with its job")
    return
  }
  #expect(existing.jobID == job.jobID)
}

@Test(.timeLimit(.minutes(1))) func aCancelCheckedUnderAnOlderRosterIsRefusedUnspent() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let cancel = try harness.fleet.cancel(job.jobID)
  func checked() throws -> CheckedRequest<CancelBody> {
    try harness.checked(cancel, as: .jobCancel, from: JobObjects.submitterKinds, body: CancelBody.self)
  }
  let request = try checked()
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) { try await harness.queue.cancel(request) }
  #expect(try harness.requestRows() == before)
  #expect(try await harness.queue.cancel(cancel, jobID: job.jobID).state == .canceled)
  let repeated = try checked()
  #expect(repeated.isRepeat)
  let rows = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 2, current: 3)) { try await harness.queue.cancel(repeated) }
  #expect(try harness.requestRows() == rows)
  #expect(try await harness.queue.cancel(cancel, jobID: job.jobID).state == .canceled)
  #expect(
    harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal) == [
      ["object_type": "job-cancel"]: 2
    ])
}

@Test(.timeLimit(.minutes(1))) func aClaimCheckedUnderAnOlderRosterIsRefusedUnspent() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try await harness.heartbeat()
  let claim = try harness.fleet.claim()
  let request = try harness.checked(claim, as: .jobClaim, body: ClaimBody.self)
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) { try await harness.queue.claim(request) }
  #expect(try harness.requestRows() == before)
  guard case .offer(let offer) = try await harness.queue.claim(claim) else { throw HarnessError.noOffer }
  #expect(offer.jobID == job.jobID)
  let repeated = try harness.checked(claim, as: .jobClaim, body: ClaimBody.self)
  #expect(repeated.isRepeat)
  let rows = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 2, current: 3)) { try await harness.queue.claim(repeated) }
  #expect(try harness.requestRows() == rows)
  #expect(try await harness.queue.claim(claim) == .offer(offer))
  #expect(
    harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal) == [["object_type": "job-claim"]: 2]
  )
}

/// Refused before it is recorded, a long poll never waits.
@Test(.timeLimit(.minutes(1))) func aWaitingClaimCheckedUnderAnOlderRosterIsRefusedWithoutWaiting()
  async throws
{
  let harness = try Harness()
  try await harness.heartbeat()
  let claim = try harness.fleet.claim(waitSeconds: 25)
  let request = try harness.checked(claim, as: .jobClaim, body: ClaimBody.self)
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await value(of: Task { try await harness.queue.claim(request) })
  }
  #expect(await harness.queue.waitingClaims == 0)
  #expect(harness.sleeper.sleeperCount == 0)
  #expect(try harness.requestRows() == before)
  let waiting = Task { try await harness.queue.claim(claim) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  let job = try await harness.submit()
  guard case .offer(let offer) = try await value(of: waiting) else { throw HarnessError.noOffer }
  #expect(offer.jobID == job.jobID)
  #expect(
    harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal) == [["object_type": "job-claim"]: 1]
  )
}

@Test(.timeLimit(.minutes(1))) func aStartCheckedUnderAnOlderRosterIsRefusedUnspent() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let start = try harness.fleet.start(offer.jobID, attempt: offer.attempt)
  let request = try harness.checked(start, as: .attemptStart, body: AttemptReference.self)
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) { try await harness.queue.start(request) }
  // The offer stands.
  #expect(try harness.requestRows() == before)
  #expect(try await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt).state == .running)
  let repeated = try harness.checked(start, as: .attemptStart, body: AttemptReference.self)
  #expect(repeated.isRepeat)
  let rows = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 2, current: 3)) { try await harness.queue.start(repeated) }
  #expect(try harness.requestRows() == rows)
  #expect(try await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt).state == .running)
  #expect(
    harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal) == [
      ["object_type": "attempt-start"]: 2
    ])
}

@Test(.timeLimit(.minutes(1))) func aResultCheckedUnderAnOlderRosterIsRefusedUnspent() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let result = try harness.fleet.result(offer.jobID, attempt: offer.attempt, outcome: .succeeded)
  let request = try harness.checked(result, as: .attemptResult, body: ResultBody.self)
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) { try await harness.queue.report(request) }
  // The attempt runs on.
  #expect(try harness.requestRows() == before)
  #expect(
    try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt).state == .succeeded)
  let repeated = try harness.checked(result, as: .attemptResult, body: ResultBody.self)
  #expect(repeated.isRepeat)
  let rows = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 2, current: 3)) { try await harness.queue.report(repeated) }
  #expect(try harness.requestRows() == rows)
  #expect(
    try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt).state == .succeeded)
  #expect(
    harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal) == [
      ["object_type": "attempt-result"]: 2
    ])
}

/// Neither the node's liveness nor the offers it lists move: the heartbeat after it, a second later, does that.
@Test(.timeLimit(.minutes(1))) func aHeartbeatCheckedUnderAnOlderRosterIsRefusedUnspent() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let heartbeat = try harness.fleet.heartbeat(
    running: [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)])
  let request = try harness.checked(heartbeat, as: .heartbeat, body: HeartbeatBody.self)
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await harness.queue.heartbeat(request, listing: request.body.running)
  }
  #expect(try harness.requestRows() == before)
  #expect(try await harness.queue.heartbeat(heartbeat).attempts.statuses == [.started])
  let repeated = try harness.checked(heartbeat, as: .heartbeat, body: HeartbeatBody.self)
  #expect(repeated.isRepeat)
  let rows = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 2, current: 3)) {
    try await harness.queue.heartbeat(repeated, listing: repeated.body.running)
  }
  #expect(try harness.requestRows() == rows)
  await expectRejection(.object(.replayed)) { try await harness.queue.heartbeat(heartbeat) }
  #expect(
    harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal) == [["object_type": "heartbeat"]: 2]
  )
}

/// Only a key holder sees it: the request's signatures verified.
@Test(.timeLimit(.minutes(1))) func theRefusalNamesBothRosterVersions() {
  let rejection = QueueRejection.rosterChanged(checked: 4, current: 5)
  #expect(rejection.reason == "roster_changed")
  #expect(
    rejection.detail == "checked under roster version 4; the coordinator holds version 5. Send it again.")
}

// MARK: - Sent again, judged under the roster held then

@Test(.timeLimit(.minutes(1))) func aSubmitterSuspendedInBetweenIsRefusedWhenItSendsAgain() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec()
  let request = try submission(spec, in: harness)
  try harness.landNextRoster { $0.update(Fleet.laptop) { $0.status = .suspended } }
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await harness.queue.submit(request, schedule: try request.body.validated(), recipients: [])
  }
  await expectRejection(.object(.signerNotActive)) { try await harness.queue.submit(spec) }
  #expect(try harness.scalar("SELECT count(*) FROM jobs") == 0)
}

/// As any start the grants deny: the offer is abandoned and the job requeued.
@Test(.timeLimit(.minutes(1))) func aStartScopedAwayInBetweenIsRefusedWhenItIsSentAgain() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  let start = try harness.fleet.start(offer.jobID, attempt: offer.attempt)
  let request = try harness.checked(start, as: .attemptStart, body: AttemptReference.self)
  try harness.landNextRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test"])) }
  await expectRejection(.rosterChanged(checked: 1, current: 2)) { try await harness.queue.start(request) }
  #expect(try await harness.job(job.jobID).attempts.last?.state == .offered)
  await expectRejection(.permissionDenied(.outOfScope)) {
    try await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt)
  }
  let record = try await harness.job(job.jobID)
  #expect(record.state == .queued)
  #expect(record.attempts.last?.endReason == .startNotPermitted)
}

@Test(.timeLimit(.minutes(1))) func anOfferScopedAwayInBetweenIsWithdrawnWhenTheHeartbeatIsSentAgain()
  async throws
{
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  let heartbeat = try harness.fleet.heartbeat(
    running: [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)])
  let request = try harness.checked(heartbeat, as: .heartbeat, body: HeartbeatBody.self)
  try harness.landNextRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test"])) }
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await harness.queue.heartbeat(request, listing: request.body.running)
  }
  #expect(try await harness.queue.heartbeat(heartbeat).attempts.statuses == [.withdrawn])
  #expect(try await harness.job(job.jobID).attempts.last?.endReason == .startNotPermitted)
}

@Test(.timeLimit(.minutes(1))) func aResultWhoseGrantIsRevokedInBetweenIsRefusedWhenItIsSentAgain()
  async throws
{
  let harness = try Harness()
  let offer = try await harness.running()
  let result = try harness.fleet.result(offer.jobID, attempt: offer.attempt, outcome: .succeeded)
  let request = try harness.checked(result, as: .attemptResult, body: ResultBody.self)
  try harness.landNextRoster {
    $0.bind(Fleet.mac, toRoleWith: [grant("node.jobs.run"), grant("node.heartbeat")])
  }
  await expectRejection(.rosterChanged(checked: 1, current: 2)) { try await harness.queue.report(request) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt)
  }
  #expect(try await harness.job(offer.jobID).state == .running)
}

// MARK: - Checked once, before it is recorded

/// A claim is recorded before it waits, so a roster adopted during the wait does not refuse it: each placement
/// pass judges the node under the roster held then, and a node suspended meanwhile is offered nothing.
@Test(.timeLimit(.minutes(1))) func aNodeSuspendedWhileItsClaimWaitsIsOfferedNothing() async throws {
  let harness = try Harness(published: false)
  _ = try await harness.queue.publishRoster(harness.fleet.roster.encoded)
  try await harness.heartbeat()
  let waiting = Task { try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 25)) }
  try await eventually { await harness.queue.waitingClaims == 1 && harness.sleeper.sleeperCount == 1 }
  let suspended = try harness.fleet.successor(of: harness.fleet.roster) {
    $0.update(Fleet.mac) { $0.status = .suspended }
  }
  #expect(try await harness.queue.publishRoster(suspended.encoded).adopted != nil)
  _ = try await harness.submit()
  harness.sleeper.advance(by: .seconds(25))
  #expect(try await value(of: waiting) == .noWork)
  #expect(try harness.scalar("SELECT count(*) FROM attempts") == 0)
  #expect(harness.queue.metrics.series(MetricCatalog.queueRosterChangedTotal).isEmpty)
}
