import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// MARK: Double claims

@Test(.timeLimit(.minutes(1))) func concurrentClaimsForOneJobYieldExactlyOneOffer() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let nodes = [Fleet.mac, Fleet.otherMac, Fleet.vault]
  for node in nodes { try await harness.heartbeat(node) }
  let claims = try nodes.flatMap { node in try (0..<3).map { _ in try harness.fleet.claim(by: node) } }
  let outcomes = try await withThrowingTaskGroup(of: ClaimOutcome.self) { group in
    for claim in claims { group.addTask { try await harness.queue.claim(claim) } }
    return try await group.reduce(into: []) { $0.append($1) }
  }
  #expect(outcomes.filter { $0 != .noWork }.count == 1)
  #expect(try harness.scalar("SELECT count(*) FROM attempts") == 1)
}

@Test(.timeLimit(.minutes(1))) func aRepeatedClaimReturnsTheSameOfferNeverASecondAttempt() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  _ = try await harness.submit()
  try await harness.heartbeat()
  let claim = try harness.fleet.claim()
  let first = try await harness.queue.claim(claim)
  #expect(try await harness.queue.claim(claim) == first)
  #expect(try await harness.queue.claim(try mirrored(claim)) == first)
  #expect(try harness.scalar("SELECT count(*) FROM attempts") == 1)
}

@Test(.timeLimit(.minutes(1))) func aRepeatedClaimAfterItsOfferEndedIsAReplay() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  try await harness.heartbeat()
  let claim = try harness.fleet.claim()
  guard case .offer(let offer) = try await harness.queue.claim(claim) else { throw HarnessError.noOffer }
  try await harness.start(offer)
  await expectRejection(.object(.replayed)) { try await harness.queue.claim(claim) }
}

@Test(.timeLimit(.minutes(1))) func aClaimWithNoWorkCannotBeReplayed() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  let claim = try harness.fleet.claim()
  #expect(try await harness.queue.claim(claim) == .noWork)
  await expectRejection(.object(.replayed)) { try await harness.queue.claim(claim) }
}

// A claim passes freshness through the whole of second expiry + 120; its replay record must last as long
// (cerebryte#21).
@Test(.timeLimit(.minutes(1))) func aClaimCannotBeReplayedInTheLastSecondItCanPassFreshness() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  let claim = try harness.fleet.claim()
  #expect(try await harness.queue.claim(claim) == .noWork)
  let lastFreshSecond =
    try SignedObject(parsing: claim).header.expiresAt + SignedObjectVerifier.clockTolerance
  harness.clock.advance(by: TimeInterval(lastFreshSecond) + 0.999 - harness.clock.now().timeIntervalSince1970)
  await expectRejection(.object(.replayed)) { try await harness.queue.claim(claim) }
}

@Test(.timeLimit(.minutes(1))) func aNodeWithoutAHeartbeatGetsNoWork() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  await expectRejection(.heartbeatRequired) { try await harness.claim() }
}

// MARK: Heartbeats

@Test(.timeLimit(.minutes(1))) func aStaleHeartbeatChangesNothing() async throws {
  let harness = try Harness()
  let now = harness.clock.unixSeconds
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(issuedAt: now))
  let older = try harness.fleet.heartbeat(
    capacity: Capacity(memoryBytes: 1, cpuMillis: 0, gpus: 0, macosVMSlots: 0), issuedAt: now - 1)
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(older) }
  #expect(try harness.scalar("SELECT memory_bytes FROM nodes") == Fleet.defaultCapacity.memoryBytes)
  // Not recorded against replay: nothing was accepted.
  #expect(try harness.scalar("SELECT count(*) FROM replay_entries") == 1)
}

@Test(.timeLimit(.minutes(1))) func aReplayedOrMirroredHeartbeatIsRefused() async throws {
  let harness = try Harness()
  let heartbeat = try harness.fleet.heartbeat()
  _ = try await harness.queue.heartbeat(heartbeat)
  await expectRejection(.object(.replayed)) { try await harness.queue.heartbeat(heartbeat) }
  await expectRejection(.object(.replayed)) { try await harness.queue.heartbeat(try mirrored(heartbeat)) }
}

// MARK: Submission replays

@Test(.timeLimit(.minutes(1))) func aReplayedOrMirroredSubmitReturnsTheSameJob() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec()
  let job = try await harness.submit(spec)
  #expect(try await harness.queue.submit(spec) == .existing(job))
  #expect(try await harness.queue.submit(try mirrored(spec)) == .existing(job))
  #expect(try harness.scalar("SELECT count(*) FROM jobs") == 1)
}

@Test(.timeLimit(.minutes(1))) func concurrentIdenticalSubmitsQueueOneJob() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec()
  let outcomes = try await withThrowingTaskGroup(of: SubmitOutcome.self) { group in
    for _ in 0..<8 { group.addTask { try await harness.queue.submit(spec) } }
    return try await group.reduce(into: []) { $0.append($1) }
  }
  let created = outcomes.compactMap { if case .created(let job) = $0 { job } else { nil } }
  #expect(created.count == 1)
  #expect(
    outcomes.allSatisfy { outcome in
      switch outcome {
      case .created(let job), .existing(let job): job.jobID == created.first?.jobID
      }
    })
  #expect(try harness.scalar("SELECT count(*) FROM jobs") == 1)
}

@Test(.timeLimit(.minutes(1))) func theSameUniqueIDWithADifferentBodyIsAConflict() async throws {
  let harness = try Harness()
  let uniqueID = SignedObjectHeader.newUniqueID()
  _ = try await harness.submit(try harness.fleet.jobSpec(uniqueID: uniqueID))
  var other = Fleet.defaultSchedule
  other.jobClass = "deploy"
  await expectRejection(.conflictingResubmission) {
    try await harness.queue.submit(try harness.fleet.jobSpec(schedule: other, uniqueID: uniqueID))
  }
}

@Test(.timeLimit(.minutes(1))) func aSubmitWhoseReplayRecordOutlivedItsJobIsRefusedAndAFreshOneIsAccepted()
  async throws
{
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec()
  // A replay record without its job, as a restore can leave: the object stays spent.
  let object = try SignedObject(parsing: spec)
  let replayStore = SQLiteReplayStore(database: harness.database)
  #expect(
    try replayStore.insert(
      ReplayKey(signer: object.header.signer, uniqueID: object.header.uniqueID),
      retainUntil: Date(timeIntervalSince1970: TimeInterval(object.header.expiresAt + 120)),
      at: harness.clock.now()))
  await expectRejection(.object(.replayed)) { try await harness.queue.submit(spec) }
  #expect(try harness.scalar("SELECT count(*) FROM jobs") == 0)
  _ = try await harness.submit(try harness.fleet.jobSpec())
}

@Test(.timeLimit(.minutes(1))) func resubmittingAfterARestartIsStillIdempotent() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let spec = try fleet.jobSpec()
  var first: SubmitOutcome
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    first = try await queue.submit(spec)
  }
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests())
  guard case .created(let job) = first else { throw HarnessError.notCreated }
  #expect(try await queue.submit(spec) == .existing(job))
}

// MARK: Stale and fenced attempts

@Test(.timeLimit(.minutes(1))) func startOrResultForAnAbandonedAttemptIsStale() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  await expectRejection(.staleAttempt) { try await harness.start(offer) }
  await expectRejection(.staleAttempt) { try await harness.report(offer, .refused) }
  #expect(try await harness.job(offer.jobID).state == .queued)
}

@Test(.timeLimit(.minutes(1))) func aResultForALostAttemptIsStaleAndChangesNothing() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.sweep(after: 181)
  let before = try await harness.job(offer.jobID)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .succeeded) }
  #expect(try await harness.job(offer.jobID) == before)
}

@Test(.timeLimit(.minutes(1))) func outcomesMustFitTheAttempt() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .succeeded) }
  try await harness.start(offer)
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .refused) }
}

@Test(.timeLimit(.minutes(1))) func aResultIsAcceptedOnceAndItsRepeatAnswersTheSame() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let result = try harness.fleet.result(offer.jobID, attempt: offer.attempt, outcome: .succeeded)
  let first = try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt)
  #expect(try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt) == first)
  #expect(
    try await harness.queue.report(try mirrored(result), jobID: offer.jobID, attempt: offer.attempt) == first)
  await expectRejection(.staleAttempt) { try await harness.report(offer, .failed) }
}

@Test(.timeLimit(.minutes(1))) func startingTwiceAnswersWithTheRunningJob() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let start = try harness.fleet.start(offer.jobID, attempt: offer.attempt)
  let first = try await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt)
  #expect(try await harness.queue.start(start, jobID: offer.jobID, attempt: offer.attempt) == first)
}

// MARK: Wrong identity, path and body

@Test(.timeLimit(.minutes(1)), arguments: [Fleet.mac, Fleet.console])
func submitsSignedByNodesOrConsolesAreRefused(signer: String) async throws {
  let harness = try Harness()
  await expectRejection(.wrongIdentityKind) {
    try await harness.queue.submit(try harness.fleet.jobSpec(by: signer))
  }
}

@Test(.timeLimit(.minutes(1))) func workerRequestsSignedByOperatorsAreRefused() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let fleet = harness.fleet
  await expectRejection(.wrongIdentityKind) {
    try await harness.queue.claim(try fleet.claim(by: Fleet.laptop))
  }
  await expectRejection(.wrongIdentityKind) {
    try await harness.queue.heartbeat(try fleet.heartbeat(by: Fleet.agent))
  }
  await expectRejection(.wrongIdentityKind) {
    try await harness.queue.start(
      try fleet.start(offer.jobID, attempt: 1, by: Fleet.laptop), jobID: offer.jobID, attempt: 1)
  }
  await expectRejection(.wrongIdentityKind) {
    try await harness.queue.report(
      try fleet.result(offer.jobID, attempt: 1, outcome: .succeeded, by: Fleet.laptop), jobID: offer.jobID,
      attempt: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func anotherNodesAttemptIsNotYours() async throws {
  let harness = try Harness()
  let offer = try await harness.running(on: Fleet.mac)
  await expectRejection(.notOwn) { try await harness.report(offer, .succeeded, by: Fleet.otherMac) }
  await expectRejection(.notOwn) { try await harness.start(offer, by: Fleet.otherMac) }
  #expect(try await harness.job(offer.jobID).state == .running)
}

@Test(.timeLimit(.minutes(1))) func anotherSubmittersJobCannotBeCanceledOrSeen() async throws {
  let harness = try Harness()
  let job = try await harness.submit(by: Fleet.laptop)
  await expectRejection(.notFound) {
    try await harness.queue.cancel(try harness.fleet.cancel(job.jobID, by: Fleet.agent), jobID: job.jobID)
  }
  #expect(try await harness.job(job.jobID).state == .queued)
}

@Test(.timeLimit(.minutes(1))) func pathAndBodyMustAgree() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let other = String(repeating: "a", count: 64)
  let fleet = harness.fleet
  await expectRejection(.pathBodyMismatch) {
    try await harness.queue.cancel(try fleet.cancel(offer.jobID), jobID: other)
  }
  await expectRejection(.pathBodyMismatch) {
    try await harness.queue.start(try fleet.start(offer.jobID, attempt: 1), jobID: offer.jobID, attempt: 2)
  }
  await expectRejection(.pathBodyMismatch) {
    try await harness.queue.report(
      try fleet.result(offer.jobID, attempt: 1, outcome: .succeeded), jobID: other, attempt: 1)
  }
}

// MARK: Signed-object checks against the coordinator's roster

@Test(.timeLimit(.minutes(1))) func objectsFailingVerificationAreRefusedWithTheirReason() async throws {
  let harness = try Harness()
  let fleet = harness.fleet
  let body = try fleet.encode(JobSpecBody(schedule: Fleet.defaultSchedule, payload: Data()))
  let now = harness.clock.unixSeconds
  let cases: [(Data, SignedObjectRejection)] = [
    (try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, fleetID: Fleet.otherFleetID), .wrongFleet),
    (try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, audience: "coordinator"), .wrongAudience),
    (try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, epoch: 0), .staleEpoch),
    (try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, issuedAt: now - 3600, lifetime: 3000), .expired),
    (try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, issuedAt: now + 600), .notYetValid),
    (try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, lifetime: 86_401), .lifetimeTooLong),
    (try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, rosterVersion: 2), .rosterStale),
    (
      try fleet.sign(.jobSpec, body: body, by: Fleet.laptop, signingKey: fleet.key(Fleet.agent)),
      .invalidSignature
    ),
    (
      try fleet.sign(.jobSpec, body: body, by: "stranger", signingKey: fleet.key(Fleet.agent)), .unknownSigner
    ),
    (try fleet.signByDevelopmentKey(.jobSpec, body: body), .developmentSignerNotAccepted),
    (try fleet.sign(.jobClaim, body: body, by: Fleet.laptop), .unexpectedObjectType),
    (Data("junk".utf8), .malformed),
  ]
  for (object, reason) in cases {
    await expectRejection(.object(reason)) { try await harness.queue.submit(object) }
  }
  #expect(try harness.scalar("SELECT count(*) FROM jobs") == 0)
  #expect(try harness.scalar("SELECT count(*) FROM replay_entries") == 0)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (ObjectType.jobCancel, Int64(301)), (.jobClaim, 121), (.attemptStart, 121), (.heartbeat, 121),
    (.attemptResult, 601),
  ])
func eachRequestTypeHasItsMaximumLifetime(type: ObjectType, lifetime: Int64) async throws {
  let harness = try Harness()
  let object = try harness.fleet.sign(type, body: Data("{}".utf8), by: Fleet.mac, lifetime: lifetime)
  let jobID = String(repeating: "a", count: 64)
  await expectRejection(.object(.lifetimeTooLong)) {
    switch type {
    case .jobCancel: _ = try await harness.queue.cancel(object, jobID: jobID)
    case .jobClaim: _ = try await harness.queue.claim(object)
    case .attemptStart: _ = try await harness.queue.start(object, jobID: jobID, attempt: 1)
    case .heartbeat: _ = try await harness.queue.heartbeat(object)
    default: _ = try await harness.queue.report(object, jobID: jobID, attempt: 1)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func suspendedAndExpiredSignersAreRefused() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec(by: Fleet.agent)
  let changed = try harness.fleet.successor(of: harness.fleet.roster) { document in
    for index in document.identities.indices {
      if document.identities[index].id == Fleet.agent { document.identities[index].status = .suspended }
      if document.identities[index].id == Fleet.phone { document.identities[index].expires = Fleet.start - 1 }
    }
  }
  harness.roster.replace(with: RosterHolder.Trust(roster: changed, highestEpochSeen: 1))
  await expectRejection(.object(.signerNotActive)) { try await harness.queue.submit(spec) }
  await expectRejection(.object(.signerExpired)) {
    try await harness.queue.submit(try harness.fleet.jobSpec(by: Fleet.phone))
  }
}

@Test(.timeLimit(.minutes(1))) func aSuspendedSignersRepeatIsNotAnsweredEither() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec(by: Fleet.agent)
  _ = try await harness.submit(spec)
  let changed = try harness.fleet.successor(of: harness.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.agent {
      document.identities[index].status = .suspended
    }
  }
  harness.roster.replace(with: RosterHolder.Trust(roster: changed, highestEpochSeen: 1))
  await expectRejection(.object(.signerNotActive)) { try await harness.queue.submit(spec) }
}

@Test(.timeLimit(.minutes(1))) func withoutARosterEverySignedRequestIsRefused() async throws {
  let harness = try Harness(roster: RosterHolder(fleet: try Fleet().fleetTrust))
  await expectRejection(.rosterUnavailable) { try await harness.queue.submit(try harness.fleet.jobSpec()) }
  await expectRejection(.rosterUnavailable) {
    try await harness.queue.heartbeat(try harness.fleet.heartbeat())
  }
}

// MARK: Bands and per-identity limits

@Test(.timeLimit(.minutes(1))) func agentsMayOnlyUseBatchAndBackground() async throws {
  let harness = try Harness()
  for band in Band.allCases where band != .urgent {
    var schedule = Fleet.defaultSchedule
    schedule.band = band
    if band == .batch || band == .background {
      _ = try await harness.submit(by: Fleet.agent, schedule: schedule)
    } else {
      await expectRejection(.bandNotAllowed) {
        try await harness.queue.submit(try harness.fleet.jobSpec(by: Fleet.agent, schedule: schedule))
      }
      _ = try await harness.submit(by: Fleet.laptop, schedule: schedule)
    }
  }
}

/// The job objects' own rules refuse with the queue's reasons and details.
@Test(.timeLimit(.minutes(1))) func bodyRulesAreRefusedWithTheirReasonAndDetail() async throws {
  let harness = try Harness()
  var urgent = Fleet.defaultSchedule
  urgent.band = .urgent
  await expectRejection(.bandNotAllowed) {
    try await harness.queue.submit(try harness.fleet.jobSpec(schedule: urgent))
  }
  var empty = Fleet.defaultSchedule
  empty.resources.memoryBytes = 0
  await expectRejection(.invalidBody("memory_bytes must be positive")) {
    try await harness.queue.submit(try harness.fleet.jobSpec(schedule: empty))
  }
  await expectRejection(.invalidBody("capacity out of range")) {
    try await harness.heartbeat(capacity: Capacity(memoryBytes: 1, cpuMillis: 1, gpus: 2, macosVMSlots: 0))
  }
  let offer = try await harness.running()
  let result = ResultBody(jobID: offer.jobID, attempt: offer.attempt, outcome: .failed, reason: "two words")
  await expectRejection(.invalidBody("reason must be a token")) {
    try await harness.queue.report(
      try harness.fleet.sign(.attemptResult, body: try harness.fleet.encode(result), by: Fleet.mac),
      jobID: offer.jobID, attempt: offer.attempt)
  }
}

@Test(.timeLimit(.minutes(1))) func anAgentsTwentyFirstQueuedJobIsRefused() async throws {
  let harness = try Harness()
  for _ in 0..<20 { _ = try await harness.submit(by: Fleet.agent) }
  await expectRejection(.quotaExceeded) {
    try await harness.queue.submit(try harness.fleet.jobSpec(by: Fleet.agent))
  }
  // Nothing was recorded for the refused one; other submitters are unaffected.
  #expect(try harness.scalar("SELECT count(*) FROM replay_entries") == 20)
  _ = try await harness.submit(by: Fleet.otherAgent)
  for _ in 0..<30 { _ = try await harness.submit(by: Fleet.laptop) }
}

@Test(.timeLimit(.minutes(1))) func anAgentsThirdConcurrentRunIsNeverOffered() async throws {
  let harness = try Harness()
  for _ in 0..<3 { _ = try await harness.submit(by: Fleet.agent) }
  let first = try await harness.offer(to: Fleet.mac)
  try await harness.start(first, by: Fleet.mac)
  _ = try await harness.offer(to: Fleet.otherMac)
  try await harness.heartbeat(Fleet.vault)
  #expect(try await harness.claim(Fleet.vault) == nil)
  try await harness.report(first, .succeeded)
  #expect(try await harness.claim(Fleet.vault) != nil)
}

@Test(.timeLimit(.minutes(1))) func placementRespectsLabelsAndCapacity() async throws {
  let harness = try Harness()
  var linuxOnly = Fleet.defaultSchedule
  linuxOnly.nodeLabels = ["linux"]
  _ = try await harness.submit(schedule: linuxOnly)
  try await harness.heartbeat(Fleet.mac)
  #expect(try await harness.claim(Fleet.mac) == nil)
  #expect(try await harness.offer(to: Fleet.linux).attempt == 1)

  var large = Fleet.defaultSchedule
  large.resources.memoryBytes = 12 << 30
  _ = try await harness.submit(schedule: large)
  _ = try await harness.submit(schedule: large)
  let first = try await harness.offer(to: Fleet.mac)
  try await harness.start(first)
  #expect(try await harness.claim(Fleet.mac) == nil)  // 16 GiB node, 12 GiB in use
  try await harness.report(first, .succeeded)
  #expect(try await harness.claim(Fleet.mac) != nil)
}

// MARK: Database guarantees

@Test(.timeLimit(.minutes(1))) func terminalJobsAndEndedAttemptsCannotBeChangedEvenDirectly() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.report(offer, .succeeded)
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { try $0.run("UPDATE jobs SET state = 'queued'") }
  }
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { try $0.run("UPDATE attempts SET state = 'running'") }
  }
  #expect(try await harness.job(offer.jobID).state == .succeeded)
}

@Test(.timeLimit(.minutes(1))) func theDecisionLogIsAppendOnly() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { try $0.run("UPDATE job_events SET reason = 'edited'") }
  }
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { try $0.run("DELETE FROM job_events") }
  }
  #expect(try harness.scalar("SELECT count(*) FROM job_events") == 1)
}

@Test(.timeLimit(.minutes(1))) func theDatabaseRefusesASecondLiveAttemptForAJob() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  let jobID = try #require(Data(lowercaseHex: offer.jobID, count: 32))
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { connection in
      try connection.insertAttempt(
        AttemptRow(
          jobID: jobID, number: 2, nodeID: Fleet.otherMac, claimUniqueID: Data(repeating: 7, count: 16),
          state: .offered, offeredAt: 0, offerExpiresAt: 0, startedAt: nil, endedAt: nil, endReason: nil,
          resultObject: nil))
    }
  }
}

// MARK: One transaction per decision

@Test(.timeLimit(.minutes(1))) func aFailedSubmitLeavesNoReplayRecordSoItCanBeSentAgain() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec()
  try harness.database.withConnection { connection in
    try connection.run(
      "CREATE TEMP TRIGGER crash BEFORE INSERT ON jobs BEGIN SELECT RAISE(ABORT, 'crash'); END")
  }
  await expectRejection(.storeUnavailable) { try await harness.queue.submit(spec) }
  #expect(try harness.scalar("SELECT count(*) FROM replay_entries") == 0)
  try harness.database.withConnection { try $0.run("DROP TRIGGER temp.crash") }
  _ = try await harness.submit(spec)
}

// MARK: Quota and repeats (docs/spec/job-queue.md, "Per-identity limits", "Repeats and idempotency")

@Test(.timeLimit(.minutes(1))) func aSubmitterAtItsQueuedLimitStillGetsItsExistingJobBack() async throws {
  let harness = try Harness()
  let first = try harness.fleet.jobSpec(by: Fleet.agent)
  let job = try await harness.submit(first)
  for _ in 1..<20 { _ = try await harness.submit(by: Fleet.agent) }
  // The replay record is gone (a restore, say); the job still says the object was accepted.
  try harness.database.withConnection { try $0.run("DELETE FROM replay_entries") }
  #expect(
    try await harness.queue.submit(first) == .existing(try await harness.job(job.jobID, for: Fleet.agent)))
  await expectRejection(.quotaExceeded) { try await harness.submit(by: Fleet.agent) }
}

// MARK: The current roster

private func suspending(_ id: String, in roster: VerifiedRoster, fleet: Fleet) throws -> VerifiedRoster {
  try fleet.successor(of: roster) { document in
    if let index = document.identities.firstIndex(where: { $0.id == id }) {
      document.identities[index].status = .suspended
    }
  }
}

private func reinstating(_ id: String, in roster: VerifiedRoster, fleet: Fleet) throws -> VerifiedRoster {
  try fleet.successor(of: roster) { document in
    if let index = document.identities.firstIndex(where: { $0.id == id }) {
      document.identities[index].status = .active
    }
  }
}

@Test(.timeLimit(.minutes(1))) func aWaitingClaimPlacesWithTheCurrentRosterNotTheOneItArrivedUnder()
  async throws
{
  let harness = try Harness()
  let fleet = harness.fleet
  let suspended = try suspending(Fleet.otherAgent, in: fleet.roster, fleet: fleet)
  harness.roster.replace(with: RosterHolder.Trust(roster: suspended, highestEpochSeen: 1))
  try await harness.heartbeat()
  let claim = try fleet.claim(waitSeconds: 25)
  let waiting = Task { try await harness.queue.claim(claim) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  let reinstated = try reinstating(Fleet.otherAgent, in: suspended, fleet: fleet)
  harness.roster.replace(with: RosterHolder.Trust(roster: reinstated, highestEpochSeen: 1))
  let job = try await harness.submit(by: Fleet.otherAgent)
  guard case .offer(let offer) = try await value(of: waiting) else {
    Issue.record("the waiting claim should be offered the job")
    return
  }
  #expect(offer.jobID == job.jobID)
  #expect(try await harness.job(job.jobID, for: Fleet.otherAgent).state == .assigned)
}

@Test(.timeLimit(.minutes(1))) func aJobIsNeverCanceledOnARosterOlderThanTheOneItWasAcceptedUnder()
  async throws
{
  let harness = try Harness()
  let fleet = harness.fleet
  let suspended = try suspending(Fleet.otherAgent, in: fleet.roster, fleet: fleet)
  let reinstated = try reinstating(Fleet.otherAgent, in: suspended, fleet: fleet)
  harness.roster.replace(with: RosterHolder.Trust(roster: reinstated, highestEpochSeen: 1))
  let job = try await harness.submit(by: Fleet.otherAgent)
  harness.roster.replace(with: RosterHolder.Trust(roster: suspended, highestEpochSeen: 1))
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
  harness.roster.replace(with: RosterHolder.Trust(roster: reinstated, highestEpochSeen: 1))
  #expect(try await harness.job(job.jobID, for: Fleet.otherAgent).state == .queued)
  #expect(try await harness.claim()?.jobID == job.jobID)
}

// MARK: Waking waiting claims

@Test(.timeLimit(.minutes(1))) func cancelingAnOfferedJobWakesAClaimItWasHoldingBack() async throws {
  let harness = try Harness()
  for _ in 0..<3 { _ = try await harness.submit(by: Fleet.agent) }
  let first = try await harness.offer()
  _ = try #require(try await harness.claim())
  // The agent's third job waits behind its live-attempt limit.
  try await harness.heartbeat(Fleet.otherMac)
  let claim = try harness.fleet.claim(by: Fleet.otherMac, waitSeconds: 25)
  let waiting = Task { try await harness.queue.claim(claim) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  _ = try await harness.queue.cancel(
    try harness.fleet.cancel(first.jobID, by: Fleet.agent), jobID: first.jobID)
  try await eventually { await harness.queue.waitingClaims == 0 }
  guard case .offer = try await value(of: waiting) else {
    Issue.record("the freed slot should go to the waiting claim")
    return
  }
}

@Test(.timeLimit(.minutes(1))) func startingAnExpiredOfferWakesAClaimItWasHoldingBack() async throws {
  let harness = try Harness()
  var whole = Fleet.defaultSchedule
  whole.resources.memoryBytes = Fleet.defaultCapacity.memoryBytes
  _ = try await harness.submit(by: Fleet.laptop, schedule: whole, lifetime: 120)
  let expiring = try await harness.offer()
  _ = try await harness.submit(by: Fleet.laptop, schedule: whole)
  let claim = try harness.fleet.claim(waitSeconds: 25)
  let waiting = Task { try await harness.queue.claim(claim) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  harness.clock.advance(by: 121)
  await expectRejection(.jobExpired) { try await harness.start(expiring) }
  try await eventually { await harness.queue.waitingClaims == 0 }
  guard case .offer = try await value(of: waiting) else {
    Issue.record("the freed memory should go to the waiting claim")
    return
  }
}

// MARK: Development key

@Test(.timeLimit(.minutes(1))) func everyRequestAcceptedUnderTheDevelopmentKeyIsRecorded() async throws {
  for (trust, expected) in [(Fleet.Trust.development, Int64(5)), (.production, 0)] {
    let harness = try Harness(trust: trust)
    let offer = try await harness.running()
    try await harness.report(offer, .succeeded)
    // Submit, heartbeat, claim, start and result.
    #expect(try harness.scalar("SELECT count(*) FROM development_key_acceptances") == expected)
  }
}

// MARK: Running-attempt hoarding (docs/spec/job-queue.md, "Runtime deadline")

@Test(.timeLimit(.minutes(1))) func aNodeThatStartsJobsAndNeverFinishesLosesThemAfterTheDeadline()
  async throws
{
  let harness = try Harness()
  // The node starts work and keeps heartbeating it as running, but never reports.
  let first = try await harness.running(by: Fleet.agent)
  let second = try await harness.running(by: Fleet.agent)
  let hoarded = [first, second].map { AttemptReference(jobID: $0.jobID, attempt: $0.attempt) }
  var elapsed: Int64 = 0
  while elapsed <= 900 {
    harness.clock.advance(by: 15)
    elapsed += 15
    try await harness.heartbeat(Fleet.mac, running: hoarded)
    try await harness.heartbeat(Fleet.otherMac)
    try await harness.queue.sweep()
  }
  // Both are back in the queue for others, and the hoarder is told to stop once they are.
  for offer in [first, second] {
    #expect(try await harness.job(offer.jobID, for: Fleet.agent).stateReason == .runtimeExceeded)
  }
  harness.clock.advance(by: 30)
  try await harness.heartbeat(Fleet.otherMac)
  let retaken = [try await harness.claim(Fleet.otherMac), try await harness.claim(Fleet.otherMac)]
  #expect(retaken.compactMap(\.?.attempt) == [2, 2])
  #expect(
    try await harness.heartbeat(Fleet.mac, running: hoarded).statuses == [
      .stop(.superseded, cancelObject: nil), .stop(.superseded, cancelObject: nil),
    ])
}

// MARK: Side-effects double run on a lapsed offer (docs/spec/job-queue.md, "Offers that lapse")

@Test(.timeLimit(.minutes(1))) func aSideEffectsJobWhoseOfferLapsedIsNeverRunTwice() async throws {
  let harness = try Harness()
  var sideEffects = Fleet.defaultSchedule
  sideEffects.retrySafety = .sideEffects
  _ = try await harness.submit(schedule: sideEffects)
  // The offer lapses before the node acknowledges it.
  let offer = try await harness.offer()
  try await harness.sweep(after: 61)
  try await harness.heartbeat(Fleet.otherMac)
  #expect(try await harness.claim(Fleet.otherMac) == nil)
  // Listing it asks to start it: a late start, so the job is never offered elsewhere.
  #expect(
    try await harness.heartbeat(Fleet.mac, running: [AttemptReference(jobID: offer.jobID, attempt: 1)])
      .statuses == [.started])
  #expect(try await harness.claim(Fleet.otherMac) == nil)
  #expect(try harness.scalar("SELECT count(*) FROM attempts") == 1)
  #expect(try await harness.report(offer, .succeeded).state == .succeeded)
  #expect(harness.alerts.all.isEmpty)
}

/// A heartbeat signed while the offer stood but received after it lapsed: the node asked to start it in
/// time, and runs it only if the reply says `started`.
@Test(.timeLimit(.minutes(1)), arguments: RetrySafety.allCases)
func aHeartbeatInFlightAsTheOfferLapsesNeitherRunsTheJobTwiceNorRaisesAnAlert(safety: RetrySafety)
  async throws
{
  let harness = try Harness()
  var schedule = Fleet.defaultSchedule
  schedule.retrySafety = safety
  _ = try await harness.submit(schedule: schedule)
  let offer = try await harness.offer()
  let signed = try harness.fleet.heartbeat(
    running: [AttemptReference(jobID: offer.jobID, attempt: 1)], issuedAt: offer.offerExpiresAt - 1)
  harness.clock.advance(by: TimeInterval(offer.offerExpiresAt + 2 - harness.clock.unixSeconds))
  let replies = try await harness.queue.heartbeat(signed).attempts
  try await harness.heartbeat(Fleet.otherMac)
  let elsewhere = try await harness.claim(Fleet.otherMac)
  if safety == .sideEffects {
    // Held, so the late request starts it, and it runs on this node only.
    #expect(replies.statuses == [.started])
    #expect(elsewhere == nil)
    #expect(try await harness.job(offer.jobID).state == .running)
  } else {
    // Requeued as it lapsed: the node is told not to run it, and another node may.
    #expect(replies.statuses == [.withdrawn])
    #expect(elsewhere?.attempt == 2)
  }
  #expect(harness.alerts.all.isEmpty)
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 0)
}

// MARK: The error behind store_unavailable

func storeErrors(_ harness: Harness) -> [(kind: String, code: Int32?, message: String, suppressed: Int)] {
  harness.notices.all.compactMap {
    if case .storeError(let kind, let code, let message, let suppressed) = $0 {
      (kind, code, message, suppressed)
    } else {
      nil
    }
  }
}

@Test(.timeLimit(.minutes(1))) func aStoreFailureOnARequestIsNoticedWithItsKindAndCode() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec()
  try harness.database.withConnection { connection in
    try connection.run(
      "CREATE TEMP TRIGGER crash BEFORE INSERT ON jobs BEGIN SELECT RAISE(ABORT, 'crash'); END")
  }
  await expectRejection(.storeUnavailable) { try await harness.queue.submit(spec) }
  let errors = storeErrors(harness)
  #expect(errors.count == 1)
  #expect(errors.first?.kind == "constraint")
  #expect(errors.first?.code == 1811)
  #expect(errors.first?.message == "crash")
}

@Test(.timeLimit(.minutes(1))) func aStoreErrorNoticeBoundsTheMessage() {
  let notice = QueueNotice.storeError(
    SQLiteError(kind: .full, code: 13, message: String(repeating: "x", count: 5_000)), suppressed: 0)
  guard case .storeError(let kind, let code, let message, _) = notice else {
    Issue.record("not a store error")
    return
  }
  #expect(kind == "full")
  #expect(code == 13)
  #expect(message.count == QueueNotice.storeErrorMessageLimit)
}

@Test(.timeLimit(.minutes(1))) func aStoreErrorOfNoSQLiteKindIsNoticedAsOther() {
  struct Odd: Error, CustomStringConvertible { let description = "odd" }
  #expect(
    QueueNotice.storeError(Odd(), suppressed: 2)
      == .storeError(kind: "other", code: nil, message: "odd", suppressed: 2))
}

@Test(.timeLimit(.minutes(1))) func everyKindOfSQLiteErrorIsAMetricLabel() {
  for kind in SQLiteError.Kind.allCases {
    #expect(StoreErrorKind(rawValue: kind.rawValue) != nil, "\(kind.rawValue)")
  }
}

// A full disk fails every request: each failure is counted, and one of its kind is noticed per window, with the
// number not noticed since the last.
@Test(.timeLimit(.minutes(1))) func aHundredStoreFailuresOfOneKindAreCountedAndNoticedOnce() async throws {
  let harness = try Harness()
  try harness.database.withConnection { connection in
    try connection.run(
      "CREATE TEMP TRIGGER crash BEFORE INSERT ON jobs BEGIN SELECT RAISE(ABORT, 'crash'); END")
  }
  for index in 1...100 {
    await expectRejection(.storeUnavailable) {
      try await harness.queue.submit(try harness.fleet.jobSpec())
    }
    if index == 1 { #expect(storeErrors(harness).map(\.suppressed) == [0]) }
  }
  #expect(storeErrors(harness).count == 1)
  #expect(harness.queue.metrics.series(MetricCatalog.storeErrorsTotal) == [["kind": "constraint"]: 100])
  harness.clock.advance(by: TimeInterval(StoreErrorReporter.logWindowSeconds))
  await expectRejection(.storeUnavailable) {
    try await harness.queue.submit(try harness.fleet.jobSpec())
  }
  #expect(storeErrors(harness).map(\.suppressed) == [0, 99])
  #expect(harness.queue.metrics.series(MetricCatalog.storeErrorsTotal) == [["kind": "constraint"]: 101])
}
