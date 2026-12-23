import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// What the queue counts and gauges (docs/spec/metrics.md; docs/operations.md, "Observability"): each change once,
// and only once it is stored.

private func reference(_ offer: Offer) -> AttemptReference {
  AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
}

private func node(_ id: String) -> [String: String] { ["node": id] }

private func transition(_ to: String, _ reason: String) -> [String: String] { ["to": to, "reason": reason] }

private extension Harness {
  func counted(_ family: MetricFamily) -> [[String: String]: Double] { queue.metrics.series(family) }
}

// MARK: Transitions

@Test(.timeLimit(.minutes(1))) func eachStepOfAJobsLifeIsCountedOnce() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  #expect(
    harness.counted(MetricCatalog.queueTransitionsTotal) == [
      transition("queued", "submitted_under_development_key"): 1, transition("assigned", "offered"): 1,
      transition("running", "started"): 1,
    ])
  try await harness.report(offer, .succeeded)
  #expect(harness.counted(MetricCatalog.queueTransitionsTotal)[transition("succeeded", "succeeded")] == 1)
  #expect(harness.counted(MetricCatalog.queueTransitionsTotal).values.reduce(0, +) == 4)
}

@Test(.timeLimit(.minutes(1))) func aRepeatedRequestCountsNothingTwice() async throws {
  let harness = try Harness()
  let spec = try harness.fleet.jobSpec(by: Fleet.laptop)
  _ = try await harness.queue.submit(spec)
  _ = try await harness.queue.submit(spec)
  #expect(
    harness.counted(MetricCatalog.queueTransitionsTotal) == [
      transition("queued", "submitted_under_development_key"): 1
    ])
}

@Test(.timeLimit(.minutes(1))) func aTransactionThatRollsBackCountsNothing() async throws {
  let harness = try Harness()
  try harness.database.withConnection {
    try $0.run(
      "CREATE TRIGGER refuse_events BEFORE INSERT ON job_events BEGIN SELECT RAISE(ABORT, 'no'); END")
  }
  await expectRejection(.storeUnavailable) { try await harness.submit() }
  #expect(harness.counted(MetricCatalog.queueTransitionsTotal).isEmpty)
  try harness.database.withConnection { try $0.run("DROP TRIGGER refuse_events") }
  _ = try await harness.submit()
  #expect(harness.counted(MetricCatalog.queueTransitionsTotal).values.reduce(0, +) == 1)
}

@Test(.timeLimit(.minutes(1))) func aFencedAttemptIsCountedOncePerFence() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try await harness.report(offer, .infrastructureFailure)
  // The job is queued again; a newer attempt supersedes the first, which its node still lists.
  harness.clock.advance(by: 31)
  let second = try await harness.offer()
  try await harness.start(second)
  for _ in 0..<3 { try await harness.heartbeat(Fleet.mac, running: [reference(offer)]) }
  #expect(
    harness.counted(MetricCatalog.queueTransitionsTotal)[transition("running", "fenced_superseded")] == 1)
}

// MARK: Nodes

@Test(.timeLimit(.minutes(1))) func lapsedOffersAreCountedPerNodeAndTheThirdExcludesTheNode() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  for _ in 1...3 {
    _ = try await harness.offer(to: Fleet.mac)
    try await harness.heartbeat(Fleet.mac)
    try await harness.sweep(after: 61)
  }
  #expect(harness.counted(MetricCatalog.nodeOffersLapsedTotal) == [node(Fleet.mac): 3])
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal) == [node(Fleet.mac): 1])
  #expect(harness.counted(MetricCatalog.nodeOverCapacityTotal).isEmpty)
  #expect(harness.counted(MetricCatalog.queueTransitionsTotal)[transition("queued", "node_suspect")] == 3)
  // Another lapse after the exclusion changes nothing there.
  #expect(try await harness.offer(to: Fleet.otherMac).attempt == 4)
  try await harness.heartbeat(Fleet.otherMac)
  try await harness.sweep(after: 61)
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal) == [node(Fleet.mac): 1])
}

@Test(.timeLimit(.minutes(1))) func anOfferThatTimesOutOnALiveNodeIsCountedAsLapsed() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  _ = try await harness.offer()
  harness.clock.advance(by: 61)
  try await harness.heartbeat()
  try await harness.queue.sweep()
  #expect(harness.counted(MetricCatalog.nodeOffersLapsedTotal) == [node(Fleet.mac): 1])
  #expect(
    harness.counted(MetricCatalog.queueTransitionsTotal)[transition("queued", "offer_timed_out")] == 1)
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func startsRefusedForTheNodesOwnReportAreCountedAsOverCapacity() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let low = Capacity(memoryBytes: 1 << 20, cpuMillis: 8000, gpus: 1, macosVMSlots: 2)
  for _ in 0..<3 {
    let offer = try await harness.offer()
    try await harness.heartbeat(capacity: low, running: [reference(offer)])
  }
  #expect(harness.counted(MetricCatalog.nodeOverCapacityTotal) == [node(Fleet.mac): 3])
  #expect(harness.counted(MetricCatalog.nodeOffersLapsedTotal).isEmpty)
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal) == [node(Fleet.mac): 1])
}

@Test(.timeLimit(.minutes(1))) func aRefusalExcludesTheNodeFromTheJobAndIsCountedOnce() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  try await harness.report(offer, .refused)
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal) == [node(Fleet.mac): 1])
  #expect(
    harness.counted(MetricCatalog.queueTransitionsTotal)[transition("queued", "refused_by_worker")] == 1)
}

@Test(.timeLimit(.minutes(1))) func protocolViolationsAreCountedOncePerAttempt() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .succeeded) }
  await expectRejection(.outcomeNotAllowed) { try await harness.report(offer, .failed) }
  #expect(
    harness.counted(MetricCatalog.nodeProtocolViolationsTotal) == [
      ["node": Fleet.mac, "reason": "started_without_acknowledgment"]: 1
    ])
}

@Test(.timeLimit(.minutes(1))) func anotherNodesAttemptListedByANodeIsCountedAsItsViolation() async throws {
  let harness = try Harness()
  _ = try await harness.running(on: Fleet.mac)
  let theirs = try await harness.running(on: Fleet.otherMac, by: Fleet.agent)
  try await harness.heartbeat(Fleet.mac, running: [reference(theirs)])
  try await harness.heartbeat(Fleet.mac, running: [reference(theirs)])
  #expect(
    harness.counted(MetricCatalog.nodeProtocolViolationsTotal) == [
      ["node": Fleet.mac, "reason": "fenced_not_assigned_to_node"]: 1
    ])
}

// MARK: Counting never fails a request

@Test(.timeLimit(.minutes(1))) func anExclusionTheStoreCannotSayIsNotCountedAndTheRequestStillSucceeds()
  async throws
{
  var tuning = QueuePolicy.Tuning()
  tuning.abandonedOffersBeforeExclusion = 1
  let harness = try Harness(policy: try QueuePolicy(tuning))
  let job = try await harness.submit()
  _ = try await harness.offer()
  try harness.database.withConnection {
    try $0.run("ALTER TABLE job_refusals RENAME TO job_refusals_unreadable")
  }
  try await harness.sweep(after: 61)
  #expect(try await harness.job(job.jobID).state == .queued)
  #expect(harness.counted(MetricCatalog.nodeOffersLapsedTotal) == [node(Fleet.mac): 1])
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func anExclusionIsCountedOnlyWhereTheLapseCrossesTheThreshold() async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.abandonedOffersBeforeExclusion = 2
  let harness = try Harness(policy: try QueuePolicy(tuning))
  _ = try await harness.submit()
  _ = try await harness.offer()
  try await harness.sweep(after: 61)
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal).isEmpty)
  try await harness.heartbeat()
  _ = try await harness.claim()
  try await harness.sweep(after: 61)
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal) == [node(Fleet.mac): 1])
  // The offer is lapsed by the other node too: its own count of one is below the threshold.
  _ = try await harness.offer(to: Fleet.otherMac)
  try await harness.sweep(after: 61)
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal) == [node(Fleet.mac): 1])
}

/// A threshold lowered under a node's pending offer excludes the node without an event, so the lapse that follows
/// is not the crossing.
@Test(.timeLimit(.minutes(1)))
func aLapseAfterALoweredThresholdAlreadyExcludedTheNodeIsNotCounted() async throws {
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.submit()
  for _ in 1...2 {
    _ = try await harness.offer()
    try await harness.sweep(after: 61)
  }
  _ = try await harness.offer()
  try await harness.tune { $0.abandonedOffersBeforeExclusion = 1 }
  try await harness.sweep(after: 61)
  #expect(harness.counted(MetricCatalog.nodeOffersLapsedTotal) == [node(Fleet.mac): 3])
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aSweepWhoseMetricsCannotBeReadStillSweepsAndLeavesTheGaugesAsTheyWere()
  async throws
{
  let harness = try Harness()
  _ = try await harness.submit()
  try await harness.queue.sweep()
  #expect(harness.counted(MetricCatalog.queueJobs)[["state": "queued"]] == 1)
  _ = try await harness.submit(by: Fleet.agent)
  try harness.database.withConnection {
    try $0.run("ALTER TABLE enrollment_requests RENAME COLUMN response TO response_unreadable")
  }
  try await harness.sweep(after: 1)
  #expect(harness.counted(MetricCatalog.queueJobs)[["state": "queued"]] == 1)
  // The read that failed is noticed under its own error, then the refresh under the queue's reason.
  #expect(storeErrors(harness).map(\.kind) == ["other"])
  #expect(harness.notices.all.count == 2)
  guard case .metricsRefreshFailed(let reason)? = harness.notices.all.last else {
    Issue.record("no notice of the failed refresh")
    return
  }
  #expect(reason == "store_unavailable")
}

// MARK: Authorization

@Test(.timeLimit(.minutes(1))) func everyGrantDecisionIsCountedWithItsPermissionAndResult() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  let decisions = harness.counted(MetricCatalog.authzDecisionsTotal)
  let heartbeat = [
    "verifier": "coordinator", "permission": "node.heartbeat", "result": "allowed", "reason": "none",
  ]
  #expect(decisions[heartbeat] == 1)
  try harness.changeRoster { $0.bind(Fleet.mac, toRoleWith: []) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.heartbeat() }
  let denied = [
    "verifier": "coordinator", "permission": "node.heartbeat", "result": "denied",
    "reason": "permission_not_granted",
  ]
  #expect(harness.counted(MetricCatalog.authzDecisionsTotal)[denied] == 1)
}

// MARK: Gauges

/// While the clock refuses new work the sweep changes nothing in the queue, not even an offer past its timeout, and
/// runs no sealing check, but still reads the gauges and raises a stale roster, so what the coordinator reports stays
/// current.
@Test(.timeLimit(.minutes(1))) func aSweepWhileTheClockRefusesWorkReportsButChangesNothing() async throws {
  let harness = try Harness(clockRefusals: { ClockRefusals(refusedSeconds: 0, takingWorkSince: nil) })
  _ = try await harness.submit()
  let offer = try await harness.offer()
  _ = try await harness.submit(by: Fleet.agent)
  try await harness.queue.sweep()
  harness.clock.advance(by: 3_600)
  try await harness.heartbeat()
  try await harness.queue.sweep()
  #expect(harness.counted(MetricCatalog.queueJobs)[["state": "queued"]] == 1)
  #expect(harness.counted(MetricCatalog.queueJobs)[["state": "assigned"]] == 1)
  #expect(try await harness.queue.job(offer.jobID, for: Fleet.laptop).attempts.map(\.state) == [.offered])
  #expect(harness.alerts.everything.contains { if case .rosterStale = $0 { true } else { false } })
  #expect(!harness.alerts.everything.contains { if case .nodeWithoutPrekey = $0 { true } else { false } })
}

@Test(.timeLimit(.minutes(1))) func gaugesFromTheDatabaseAreReadBySweepsAndNotBefore() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  #expect(harness.counted(MetricCatalog.queueJobs).isEmpty)
  try await harness.queue.sweep()
  let queued = ["state": "queued"]
  #expect(harness.counted(MetricCatalog.queueJobs)[queued] == 1)
  // A change between sweeps is not seen until the next: reading the metrics runs no SQL.
  _ = try await harness.submit(by: Fleet.agent)
  #expect(harness.counted(MetricCatalog.queueJobs)[queued] == 1)
  harness.clock.advance(by: 20)
  try await harness.queue.sweep()
  #expect(harness.counted(MetricCatalog.queueJobs)[queued] == 2)
}

@Test(.timeLimit(.minutes(1))) func theSweepGaugesEqualADirectCountOfTheQueue() async throws {
  let harness = try Harness()
  let running = try await harness.running()
  var interactive = Fleet.defaultSchedule
  interactive.band = .interactive
  _ = try await harness.submit(schedule: interactive)
  _ = try await harness.submit()
  _ = try await harness.submit(by: Fleet.agent)
  harness.clock.advance(by: 90)
  try await harness.heartbeat(running: [reference(running)])
  try await harness.queue.sweep()
  for state in ["queued", "assigned", "running", "cancel_requested", "outcome_unknown"] {
    let direct = try harness.scalar("SELECT count(*) FROM jobs WHERE state = ?1", [.text(state)])
    #expect(harness.counted(MetricCatalog.queueJobs)[["state": state]] == Double(direct), "\(state)")
  }
  let waits = harness.counted(MetricCatalog.queueOldestWaitSeconds)
  #expect(Set(waits.keys.compactMap { $0["band"] }) == Set(BandLabel.allCases.map(\.rawValue)))
  #expect(waits[["band": "interactive"]] == 90)
  #expect(waits[["band": "urgent"]] == 0)
  #expect(harness.queue.metrics.value(MetricCatalog.queueJobsWithoutRecipient) == 0)
}

@Test(.timeLimit(.minutes(1))) func nodeGaugesFollowTheNodesHeartbeatsAndLiveness() async throws {
  let harness = try Harness()
  try await harness.heartbeat(Fleet.mac)
  harness.clock.advance(by: 10)
  try await harness.heartbeat(Fleet.otherMac)
  harness.clock.advance(by: 5)
  try await harness.queue.sweep()
  let metrics = harness.queue.metrics
  #expect(metrics.value(MetricCatalog.nodeHeartbeatAgeSeconds, node(Fleet.mac)) == 15)
  #expect(metrics.value(MetricCatalog.nodeHeartbeatAgeSeconds, node(Fleet.otherMac)) == 5)
  #expect(
    metrics.value(MetricCatalog.nodeCapacityMemoryBytes, node(Fleet.mac))
      == Double(Fleet.defaultCapacity.memoryBytes))
  #expect(
    metrics.value(MetricCatalog.nodeCapacityCpuMillis, node(Fleet.mac))
      == Double(Fleet.defaultCapacity.cpuMillis))
  #expect(
    harness.counted(MetricCatalog.nodes) == [
      ["liveness": "alive"]: 2, ["liveness": "suspect"]: 0, ["liveness": "lost"]: 0,
    ])
  try await harness.heartbeat(Fleet.mac)
  try await harness.sweep(after: 61)
  #expect(
    harness.counted(MetricCatalog.nodes) == [
      ["liveness": "alive"]: 0, ["liveness": "suspect"]: 2, ["liveness": "lost"]: 0,
    ])
  try await harness.sweep(after: 130)
  #expect(
    harness.counted(MetricCatalog.nodes) == [
      ["liveness": "alive"]: 0, ["liveness": "suspect"]: 0, ["liveness": "lost"]: 2,
    ])
}

@Test(.timeLimit(.minutes(1))) func aNodeTheRosterNoLongerListsLeavesTheMetrics() async throws {
  let harness = try Harness()
  try await harness.heartbeat(Fleet.mac)
  try await harness.heartbeat(Fleet.otherMac)
  harness.queue.metrics.increment(
    MetricCatalog.nodeOffersLapsedTotal,
    labels: [LabelValue(node: try #require(MetricNodeID(Fleet.otherMac)))])
  try await harness.queue.sweep()
  #expect(
    Set(harness.counted(MetricCatalog.nodeHeartbeatAgeSeconds).keys) == [
      node(Fleet.mac), node(Fleet.otherMac),
    ])
  try harness.changeRoster { document in document.identities.removeAll { $0.id == Fleet.otherMac } }
  try await harness.queue.sweep()
  #expect(Set(harness.counted(MetricCatalog.nodeHeartbeatAgeSeconds).keys) == [node(Fleet.mac)])
  #expect(harness.counted(MetricCatalog.nodeOffersLapsedTotal).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func theRosterGaugesFollowTheRosterAndItsCheckpoint() async throws {
  let harness = try Harness(published: false)
  _ = try await harness.queue.publishRoster(harness.fleet.roster.encoded)
  try await harness.queue.sweep()
  #expect(harness.counted(MetricCatalog.authzRosterVersion) == [["verifier": "coordinator"]: 1])
  #expect(harness.counted(MetricCatalog.authzRosterAgeSeconds).isEmpty)
  _ = try await harness.queue.publishCheckpoint(try harness.fleet.checkpoint(of: harness.fleet.roster))
  harness.clock.advance(by: 25)
  try await harness.queue.sweep()
  #expect(harness.counted(MetricCatalog.authzRosterAgeSeconds) == [["verifier": "coordinator"]: 25])
}

/// The decision to let a node run a job it lists is made inside the heartbeat's transaction.
@Test(.timeLimit(.minutes(1)))
func aDecisionInATransactionThatRollsBackIsCountedOnlyOnceItCommits() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  let low = Capacity(memoryBytes: 1 << 20, cpuMillis: 8000, gpus: 1, macosVMSlots: 2)
  let running = [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)]
  let allowed = [
    "verifier": "coordinator", "permission": "node.jobs.run", "result": "allowed", "reason": "none",
  ]
  // The claim that made the offer was one decision of its own.
  let before = harness.counted(MetricCatalog.authzDecisionsTotal)[allowed]
  try harness.database.withConnection {
    try $0.run("CREATE TRIGGER refuse_ends BEFORE UPDATE ON attempts BEGIN SELECT RAISE(ABORT, 'no'); END")
  }
  await expectRejection(.storeUnavailable) { try await harness.heartbeat(capacity: low, running: running) }
  #expect(harness.counted(MetricCatalog.authzDecisionsTotal)[allowed] == before)
  try harness.database.withConnection { try $0.run("DROP TRIGGER refuse_ends") }
  try await harness.heartbeat(capacity: low, running: running)
  #expect(harness.counted(MetricCatalog.authzDecisionsTotal)[allowed] == (before ?? 0) + 1)
}

/// The denial is decided inside the heartbeat's transaction, which a trigger then rolls back.
@Test(.timeLimit(.minutes(1)))
func aDenialInsideARolledBackTransactionIsStillCounted() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  try harness.changeRoster {
    $0.bind(
      Fleet.mac, toRoleWith: [Grant(permission: "node.heartbeat", scope: GrantScope(), condition: .none)])
  }
  let denied = [
    "verifier": "coordinator", "permission": "node.jobs.run", "result": "denied",
    "reason": "permission_not_granted",
  ]
  try harness.database.withConnection {
    try $0.run("CREATE TRIGGER refuse_ends BEFORE UPDATE ON attempts BEGIN SELECT RAISE(ABORT, 'no'); END")
  }
  await expectRejection(.storeUnavailable) {
    try await harness.heartbeat(running: [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)])
  }
  #expect(harness.counted(MetricCatalog.authzDecisionsTotal)[denied] == 1)
}

@Test(.timeLimit(.minutes(1)))
func anExclusionIsCountedOnlyOnceItsTransactionCommits() async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.abandonedOffersBeforeExclusion = 1
  let harness = try Harness(policy: try QueuePolicy(tuning))
  _ = try await harness.submit()
  _ = try await harness.offer()
  try harness.database.withConnection {
    try $0.run(
      "CREATE TRIGGER refuse_events BEFORE INSERT ON job_events BEGIN SELECT RAISE(ABORT, 'no'); END")
  }
  harness.clock.advance(by: 61)
  await expectRejection(.storeUnavailable) { try await harness.queue.sweep() }
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal).isEmpty)
  #expect(harness.counted(MetricCatalog.nodeOffersLapsedTotal).isEmpty)
  try harness.database.withConnection { try $0.run("DROP TRIGGER refuse_events") }
  try await harness.queue.sweep()
  #expect(harness.counted(MetricCatalog.nodeExclusionsTotal) == [node(Fleet.mac): 1])
}
