import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Grant evaluation in the scheduling plane (docs/spec/job-queue.md, "What the coordinator checks"): the
// node's own grants, against the job's cleartext schedule header; and the submitter's for cancels and reads.

// MARK: - Roster changes

extension Harness {
  /// Replaces the coordinator's roster with a successor of the fleet's genesis roster.
  func changeRoster(_ change: (inout RosterDocument) -> Void) throws {
    let next = try fleet.successor(of: fleet.roster, change)
    roster.replace(with: RosterHolder.Trust(roster: next, highestEpochSeen: 1))
  }

  /// Goes back to the genesis roster's grants, under a newer version.
  func restoreRoster() throws { try changeRoster { _ in } }
}

extension RosterDocument {
  mutating func update(_ id: String, _ change: (inout RosterIdentity) -> Void) {
    for index in identities.indices where identities[index].id == id { change(&identities[index]) }
  }

  /// Binds `id` to a new role holding only `grants`, in place of its bindings.
  mutating func bind(_ id: String, toRoleWith grants: [Grant], named name: String = "custom") {
    roles.append(RosterRole(name: name, builtin: false, grants: grants))
    update(id) { $0.bindings = [RoleBinding(role: name, scope: nil, expires: nil)] }
  }

  mutating func narrow(_ id: String, to scope: GrantScope) {
    update(id) { identity in
      for index in identity.bindings.indices { identity.bindings[index].scope = scope }
    }
  }
}

private func grant(
  _ permission: String, _ scope: GrantScope = GrantScope(), _ condition: GrantCondition = .none
)
  -> Grant
{
  Grant(permission: permission, scope: scope, condition: condition)
}

private func schedule(class jobClass: String = "build", memory: Int64 = 1 << 30, gpus: Int64? = nil)
  -> Schedule
{
  Schedule(
    jobClass: jobClass, resources: ResourceRequest(memoryBytes: memory, gpus: gpus), retrySafety: .idempotent,
    maxRuntimeSeconds: 600)
}

// MARK: - Claim and placement

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeThatDoesNotHoldRunIsRefusedAClaimAndNothingIsRecorded() async throws
{
  let harness = try Harness()
  _ = try await harness.submit()
  try await harness.heartbeat()
  try harness.changeRoster { $0.bind(Fleet.mac, toRoleWith: [grant("node.heartbeat")]) }
  let claim = try harness.fleet.claim()
  await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.queue.claim(claim) }
  try harness.restoreRoster()
  guard case .offer = try await harness.queue.claim(claim) else {
    Issue.record("the refused claim was recorded")
    return
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anExpiredRunBindingIsRefusedAClaim() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  try harness.changeRoster { document in
    document.update(Fleet.mac) { $0.bindings[0].expires = Fleet.start - 1 }
  }
  await expectRejection(.permissionDenied(.bindingExpired)) { try await harness.claim() }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func placementSkipsJobsOutsideTheNodesRunScope() async throws {
  let harness = try Harness()
  let build = try await harness.submit(schedule: schedule(class: "build"))
  let test = try await harness.submit(schedule: schedule(class: "test-unit"))
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test-*"])) }
  let offer = try await harness.offer()
  #expect(offer.jobID == test.jobID)
  #expect(try await harness.claim() == nil)
  #expect(try await harness.job(build.jobID).state == .queued)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func placementNeedsOneOfTheNodesOwnLabelsInScope() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(nodeLabels: ["linux"])) }
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(nodeLabels: ["mac*"])) }
  #expect(try await harness.claim() != nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPrefixDoesNotEscalateToALongerClass() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: schedule(class: "buildevil"))
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["build-*"])) }
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNarrowingCannotWidenTheRolesScope() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: schedule(class: "deploy"))
  try harness.changeRoster { document in
    document.bind(
      Fleet.mac,
      toRoleWith: [
        grant("node.jobs.run", GrantScope(jobClasses: ["build"])), grant("node.heartbeat"),
      ])
    document.narrow(Fleet.mac, to: GrantScope(jobClasses: ["*"]))
  }
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
}

/// The roster refuses a node without caps, so placement never sees one; its own check fails closed as well.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterWithANodeWithoutCapsIsRefused() async throws {
  let harness = try Harness()
  #expect(throws: RosterRejection.missingCapacityCaps) {
    try harness.changeRoster { $0.update(Fleet.mac) { $0.capacityCaps = nil } }
  }
  #expect(throws: RosterRejection.missingCapacityCaps) {
    try harness.changeRoster { $0.update(Fleet.mac) { $0.capacityCaps?.cpuMillis = nil } }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func capsBoundWhatANodeIsOfferedAndTheReportedCapacityIsKept() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: schedule(memory: 2 << 30))
  _ = try await harness.submit(schedule: schedule(memory: 1 << 30, gpus: 1))
  try harness.changeRoster {
    $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 1 << 30, cpuMillis: 16_000, gpus: 0) }
  }
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
  #expect(try harness.scalar("SELECT memory_bytes FROM nodes WHERE node_id = 'mac-1'") == 16 << 30)
  #expect(try harness.scalar("SELECT gpus FROM nodes WHERE node_id = 'mac-1'") == 1)
  try harness.changeRoster {
    $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 2 << 30, cpuMillis: 16_000) }
  }
  #expect(try await harness.claim() != nil)
  // The first job holds all 2 GiB the cap allows.
  #expect(try await harness.claim() == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCapLoweredBelowWhatIsInUseOffersNothingMore() async throws {
  let harness = try Harness()
  _ = try await harness.running()
  _ = try await harness.submit()
  try harness.changeRoster {
    $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 1 << 29, cpuMillis: 16_000) }
  }
  #expect(try await harness.claim() == nil)
}

// MARK: - Start

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartTheNodeMayNoLongerMakeRequeuesTheJobWithoutARetry() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  for _ in 0..<4 {
    try harness.restoreRoster()
    let offer = try await harness.offer()
    try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test"])) }
    await expectRejection(.permissionDenied(.outOfScope)) { try await harness.start(offer) }
    let record = try await harness.job(job.jobID)
    #expect(record.state == .queued)
    #expect(record.infrastructureRetries == 0)
    #expect(record.attempts.last?.endReason == .startNotPermitted)
    #expect(record.attempts.last?.state == .abandoned)
  }
  // Four refused starts, above the abandonment threshold: the node is not excluded from the job.
  try harness.restoreRoster()
  #expect(try await harness.claim()?.jobID == job.jobID)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartRefusedForGrantsChecksTheJobsClassNotTheClaimsTime() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  try harness.changeRoster { $0.bind(Fleet.mac, toRoleWith: [grant("node.heartbeat")]) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.start(offer) }
}

/// The node's hold on `node.jobs.run` is checked before the attempt is looked up, so a node without it learns
/// nothing about which attempts exist or whose they are.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartByANodeWithoutRunIsRefusedTheSameForAnyAttempt() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  _ = try await harness.submit()
  let mine = try await harness.offer()
  let theirs = try await harness.offer(to: Fleet.otherMac)
  try harness.changeRoster { $0.bind(Fleet.mac, toRoleWith: [grant("node.heartbeat")]) }
  let missing = Offer(
    jobID: String(repeating: "0", count: 64), attempt: 1, jobSpec: mine.jobSpec,
    offerExpiresAt: mine.offerExpiresAt)
  for offer in [mine, theirs, missing] {
    await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.start(offer) }
  }
  // Refused before it was looked up: the offer stands.
  #expect(try await harness.job(mine.jobID).attempts.last?.state == .offered)
}

/// Capacity is checked again at start, against the request's roster and the node's last report: an offer that
/// no longer fits is refused like a start the grants deny.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartOverTheNodesCapIsRefusedAndRequeuesTheJobWithoutARetry()
  async throws
{
  let harness = try Harness()
  let job = try await harness.submit()
  for _ in 0..<4 {
    try harness.restoreRoster()
    let offer = try await harness.offer()
    try harness.changeRoster {
      $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 1 << 29, cpuMillis: 16_000) }
    }
    await expectRejection(.rosterCapExceeded) { try await harness.start(offer) }
    let record = try await harness.job(job.jobID)
    #expect(record.state == .queued)
    #expect(record.infrastructureRetries == 0)
    #expect(record.attempts.last?.endReason == .startNotPermitted)
  }
  try harness.restoreRoster()
  #expect(try await harness.claim()?.jobID == job.jobID)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartOverTheNodesReportedCapacityIsRefused() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  var smaller = Fleet.defaultCapacity
  smaller.memoryBytes = 1 << 29
  try await harness.heartbeat(capacity: smaller)
  await expectRejection(.overCapacity) { try await harness.start(offer) }
  // The node's own report failed the check, not the roster's cap.
  #expect(try await harness.job(job.jobID).attempts.last?.endReason == .overCapacity)
}

/// A node that keeps reporting too little to start what it claimed is excluded from the job like one that lets
/// its offers lapse, and another node gets it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeBouncingOffersWithItsOwnReportIsExcludedFromTheJob() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let low = Capacity(memoryBytes: 1 << 20, cpuMillis: 8000, gpus: 1, macosVMSlots: 2)
  for _ in 0..<3 {
    let offer = try await harness.offer()
    let replies = try await harness.heartbeat(
      capacity: low, running: [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)])
    #expect(replies.statuses == [.withdrawn])
    let record = try await harness.job(job.jobID)
    #expect(record.attempts.last?.endReason == .overCapacity)
    #expect(record.infrastructureRetries == 0)
  }
  try await harness.heartbeat()
  #expect(try await harness.claim() == nil)
  #expect(try await harness.offer(to: Fleet.otherMac).jobID == job.jobID)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartTheReportAndTheCapBothRefuseIsHeldAgainstTheNode() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  try harness.changeRoster {
    $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 1 << 29, cpuMillis: 16_000) }
  }
  // Both the report and the cap fail: the report is what counts.
  var smaller = Fleet.defaultCapacity
  smaller.memoryBytes = 1 << 28
  let replies = try await harness.heartbeat(
    capacity: smaller, running: [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)])
  #expect(replies.statuses == [.withdrawn])
  #expect(try await harness.job(job.jobID).attempts.last?.endReason == .overCapacity)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartOverTheNodesGPUCapIsRefused() async throws {
  let harness = try Harness()
  _ = try await harness.submit(schedule: schedule(gpus: 1))
  let offer = try await harness.offer()
  try harness.changeRoster {
    $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 64 << 30, cpuMillis: 16_000, gpus: 0) }
  }
  await expectRejection(.rosterCapExceeded) { try await harness.start(offer) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStartWithinTheCapsIsTakenWithItsOwnShareCounted() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  let offer = try await harness.offer()
  try harness.changeRoster {
    $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 1 << 30, cpuMillis: 16_000) }
  }
  #expect(try await harness.start(offer).state == .running)
}

// MARK: - Heartbeat

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatWithoutTheHeartbeatGrantIsRefusedAndChangesNothing()
  async throws
{
  let harness = try Harness()
  try harness.changeRoster { $0.bind(Fleet.mac, toRoleWith: [grant("node.jobs.run")]) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.heartbeat() }
  #expect(try harness.scalar("SELECT count(*) FROM nodes") == 0)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aListedOfferTheNodeMayNotStartIsWithdrawnAndRequeued() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test"])) }
  let replies = try await harness.heartbeat(running: [
    AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
  ])
  #expect(replies.statuses == [.withdrawn])
  let record = try await harness.job(job.jobID)
  #expect(record.state == .queued)
  #expect(record.infrastructureRetries == 0)
  #expect(record.attempts.last?.endReason == .startNotPermitted)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLapsedOfferTheNodeMayNotStartStillCountsAsATimeout() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test"])) }
  harness.clock.advance(by: 61)
  let replies = try await harness.heartbeat(running: [
    AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
  ])
  #expect(replies.statuses == [.withdrawn])
  #expect(try await harness.job(job.jobID).attempts.last?.endReason == .offerTimedOut)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeldSideEffectsOfferTheNodeMayNotStartIsWithdrawnAndRequeued()
  async throws
{
  let harness = try Harness()
  let job = try await harness.submit(
    schedule: Schedule(
      jobClass: "build", resources: ResourceRequest(memoryBytes: 1 << 30), retrySafety: .sideEffects,
      maxRuntimeSeconds: 600))
  let offer = try await harness.offer()
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test"])) }
  harness.clock.advance(by: 61)
  let replies = try await harness.heartbeat(running: [
    AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
  ])
  #expect(replies.statuses == [.withdrawn])
  let record = try await harness.job(job.jobID)
  #expect(record.state == .queued)
  #expect(record.attempts.last?.endReason == .startNotPermitted)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRunningAttemptIsNotStoppedWhenItsGrantIsRevoked() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try harness.changeRoster { $0.narrow(Fleet.mac, to: GrantScope(jobClasses: ["test"])) }
  let replies = try await harness.heartbeat(running: [
    AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
  ])
  #expect(replies.statuses == [.started])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aListedOfferOverTheNodesCapIsWithdrawnAndRequeued() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  let offer = try await harness.offer()
  try harness.changeRoster {
    $0.update(Fleet.mac) { $0.capacityCaps = CapacityCaps(memoryBytes: 1 << 29, cpuMillis: 16_000) }
  }
  let replies = try await harness.heartbeat(running: [
    AttemptReference(jobID: offer.jobID, attempt: offer.attempt)
  ])
  #expect(replies.statuses == [.withdrawn])
  let record = try await harness.job(job.jobID)
  #expect(record.state == .queued)
  #expect(record.infrastructureRetries == 0)
  #expect(record.attempts.last?.endReason == .startNotPermitted)
}

/// The heartbeat's own report is what is checked, and each listed offer counts those still held after the
/// ones before it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatStartsOnlyTheListedOffersItsNewReportHasRoomFor() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  _ = try await harness.submit()
  let first = try await harness.offer()
  let second = try await harness.offer()
  var smaller = Fleet.defaultCapacity
  smaller.memoryBytes = 1 << 30
  let replies = try await harness.heartbeat(
    capacity: smaller,
    running: [
      AttemptReference(jobID: first.jobID, attempt: first.attempt),
      AttemptReference(jobID: second.jobID, attempt: second.attempt),
    ])
  #expect(replies.statuses == [.withdrawn, .started])
  #expect(try await harness.job(first.jobID).attempts.last?.endReason == .overCapacity)
}

/// A permission outside the catalogue allows no narrowing: this binding would otherwise load, narrow nothing
/// the node's permissions have, and leave it running every class.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNarrowingOnlyAnUncataloguedPermissionCouldTakeIsRefused() async throws {
  let harness = try Harness()
  #expect(throws: RosterRejection.scopeNotAllowed) {
    try harness.changeRoster { document in
      document.bind(
        Fleet.mac,
        toRoleWith: ["node.jobs.run", "node.heartbeat", "node.results.report", "future.permission"].map {
          grant($0)
        })
      document.narrow(Fleet.mac, to: GrantScope(tiers: ["routine"], own: true))
    }
  }
}

/// A role mixing node and submitter permissions may be narrowed on a dimension only the submitter permission
/// has; the narrowing then leaves running untouched.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNarrowingOnASubmitterDimensionLeavesRunningAsGranted() async throws {
  let harness = try Harness()
  let job = try await harness.submit(schedule: schedule(class: "deploy-prod"))
  try harness.changeRoster { document in
    document.bind(
      Fleet.mac, toRoleWith: [grant("node.jobs.run"), grant("node.heartbeat"), grant("jobs.status.read")])
    document.narrow(Fleet.mac, to: GrantScope(own: true))
  }
  try await harness.heartbeat()
  #expect(try await harness.claim()?.jobID == job.jobID)
}

// MARK: - Result

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aResultWithoutTheReportGrantIsRefusedAndNothingIsRecorded() async throws {
  let harness = try Harness()
  let offer = try await harness.running()
  try harness.changeRoster {
    $0.bind(Fleet.mac, toRoleWith: [grant("node.jobs.run"), grant("node.heartbeat")])
  }
  let result = try harness.fleet.result(offer.jobID, attempt: offer.attempt, outcome: .succeeded)
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt)
  }
  try harness.restoreRoster()
  let record = try await harness.queue.report(result, jobID: offer.jobID, attempt: offer.attempt)
  #expect(record.state == .succeeded)
}

// MARK: - Cancel

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCancelNeedsTheCancelGrantOnTheJobsClass() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try harness.changeRoster {
    $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel", GrantScope(jobClasses: ["test"], own: true))])
  }
  let cancel = try harness.fleet.cancel(job.jobID)
  await expectRejection(.permissionDenied(.outOfScope)) {
    try await harness.queue.cancel(cancel, jobID: job.jobID)
  }
  try harness.changeRoster { $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.status.read")]) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.cancel(cancel, jobID: job.jobID)
  }
  try harness.restoreRoster()
  #expect(try await harness.queue.cancel(cancel, jobID: job.jobID).state == .cancelled)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anotherSubmittersJobIsNotFoundBeforeAnyGrantIsChecked() async throws {
  let harness = try Harness()
  let job = try await harness.submit(by: Fleet.agent)
  try harness.changeRoster { $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.status.read")]) }
  await expectRejection(.notFound) {
    try await harness.queue.cancel(try harness.fleet.cancel(job.jobID), jobID: job.jobID)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDeviceCancelNeedsThePresenceKeyOfTheSigner() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try harness.changeRoster {
    $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel", GrantScope(own: true), .device)])
  }
  await expectRejection(.permissionDenied(.presenceRequired)) {
    try await harness.queue.cancel(try harness.fleet.cancel(job.jobID), jobID: job.jobID)
  }
  let touched = try harness.fleet.cancel(job.jobID, presenceKey: harness.fleet.laptopPresenceKey)
  #expect(try await harness.queue.cancel(touched, jobID: job.jobID).state == .cancelled)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPresenceKeyHeldInSoftwareDoesNotMeetTheDeviceCondition() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try harness.changeRoster { document in
    document.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel", GrantScope(own: true), .device)])
    document.update(Fleet.laptop) {
      $0.presenceKey?.protection = KeyProtection(mldsa: .software, ecdsa: .software)
    }
  }
  let touched = try harness.fleet.cancel(job.jobID, presenceKey: harness.fleet.laptopPresenceKey)
  await expectRejection(.permissionDenied(.presenceKeyNotHardware)) {
    try await harness.queue.cancel(touched, jobID: job.jobID)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anotherIdentitysPresenceKeyIsRefused() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  // The agent signs with the laptop's presence key, naming itself: the signature does not verify.
  let forged = try harness.fleet.sign(
    .jobCancel, body: harness.fleet.encode(CancelBody(jobID: job.jobID)), by: Fleet.agent, lifetime: 300,
    presenceKey: harness.fleet.laptopPresenceKey)
  await expectRejection(.object(.unknownSigner)) { try await harness.queue.cancel(forged, jobID: job.jobID) }
  // The laptop's presence slot signed with the console's presence key.
  let borrowed = try harness.fleet.cancel(job.jobID, presenceKey: harness.fleet.consolePresenceKey)
  await expectRejection(.object(.invalidSignature)) {
    try await harness.queue.cancel(borrowed, jobID: job.jobID)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aConsoleConditionIsNeverMetByARemoteCancel() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try harness.changeRoster {
    $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel", GrantScope(own: true), .console)])
  }
  let touched = try harness.fleet.cancel(job.jobID, presenceKey: harness.fleet.laptopPresenceKey)
  await expectRejection(.permissionDenied(.consoleRequired)) {
    try await harness.queue.cancel(touched, jobID: job.jobID)
  }
}

/// A repeat is checked again in full, so it keeps the presence its own signature proves.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRepeatedDeviceCancelKeepsItsPresence() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try harness.changeRoster {
    $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel", GrantScope(own: true), .device)])
  }
  let uniqueID = SignedObjectHeader.newUniqueID()
  let body = try harness.fleet.encode(CancelBody(jobID: job.jobID))
  let touched = try harness.fleet.sign(
    .jobCancel, body: body, by: Fleet.laptop, lifetime: 300, uniqueID: uniqueID,
    presenceKey: harness.fleet.laptopPresenceKey)
  #expect(try await harness.queue.cancel(touched, jobID: job.jobID).state == .cancelled)
  #expect(try await harness.queue.cancel(touched, jobID: job.jobID).state == .cancelled)
  // The same object with one byte of its presence signature, the last slot, changed.
  var forged = touched
  forged[forged.endIndex - 100] ^= 0x01
  let original = try SignedObject(parsing: touched)
  let altered = try SignedObject(parsing: forged)
  #expect(altered.contentHash == original.contentHash)
  #expect(altered.signatures.first == original.signatures.first)
  #expect(altered.signatures.last != original.signatures.last)
  await expectRejection(.object(.invalidSignature)) {
    try await harness.queue.cancel(forged, jobID: job.jobID)
  }
  // The same unique id without a presence signature is a repeat that proves no touch.
  let untouched = try harness.fleet.sign(
    .jobCancel, body: body, by: Fleet.laptop, lifetime: 300, uniqueID: uniqueID)
  await expectRejection(.permissionDenied(.presenceRequired)) {
    try await harness.queue.cancel(untouched, jobID: job.jobID)
  }
}

/// A repeat's presence signature is verified again under the current roster: once the presence key is rotated,
/// the old touch no longer verifies.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRepeatAfterThePresenceKeyIsRotatedIsRefused() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  try harness.changeRoster {
    $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel", GrantScope(own: true), .device)])
  }
  let touched = try harness.fleet.cancel(job.jobID, presenceKey: harness.fleet.laptopPresenceKey)
  #expect(try await harness.queue.cancel(touched, jobID: job.jobID).state == .cancelled)
  let rotated = try SoftwareCompositeSigningKey()
  try harness.changeRoster { document in
    document.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel", GrantScope(own: true), .device)])
    document.update(Fleet.laptop) { $0.presenceKey?.publicKey = rotated.publicKey.rawRepresentation }
  }
  await expectRejection(.object(.invalidSignature)) {
    try await harness.queue.cancel(touched, jobID: job.jobID)
  }
}

// MARK: - Reads

@Test(.timeLimit(.minutes(1)), .diagRecorded) func readingAJobNeedsTheReadGrantOnItsClass() async throws {
  let harness = try Harness()
  let job = try await harness.submit()
  #expect(try await harness.job(job.jobID).jobID == job.jobID)
  await expectRejection(.notFound) { try await harness.job(job.jobID, for: Fleet.agent) }
  try harness.changeRoster {
    $0.bind(
      Fleet.laptop, toRoleWith: [grant("jobs.status.read", GrantScope(jobClasses: ["test"], own: true))])
  }
  await expectRejection(.permissionDenied(.outOfScope)) { try await harness.job(job.jobID) }
  try harness.changeRoster { $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel")]) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.job(job.jobID) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func listingSkipsJobsOutsideTheReadScopeAndPagesOnScannedRows() async throws {
  let harness = try Harness()
  var tests: [String] = []
  for index in 0..<5 {
    let job = try await harness.submit(schedule: schedule(class: index.isMultiple(of: 2) ? "test" : "build"))
    if index.isMultiple(of: 2) { tests.append(job.jobID) }
    harness.clock.advance(by: 1)
  }
  try harness.changeRoster {
    $0.bind(
      Fleet.laptop, toRoleWith: [grant("jobs.status.read", GrantScope(jobClasses: ["test"], own: true))])
  }
  var seen: [String] = []
  var cursor: String?
  var pages = 0
  repeat {
    let page = try await harness.queue.jobs(
      for: Fleet.laptop, state: nil, band: nil, limit: 2, cursor: cursor)
    #expect(page.jobs.count <= 2)
    seen += page.jobs.map(\.jobID)
    cursor = page.nextCursor
    pages += 1
  } while cursor != nil && pages < 10
  #expect(seen == tests)
  #expect(pages == 3)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPageWithNothingReadableStillLeadsToTheNext() async throws {
  let harness = try Harness()
  var readable: String?
  for jobClass in ["build", "build", "test"] {
    let job = try await harness.submit(schedule: schedule(class: jobClass))
    if jobClass == "test" { readable = job.jobID }
    harness.clock.advance(by: 1)
  }
  try harness.changeRoster {
    $0.bind(
      Fleet.laptop, toRoleWith: [grant("jobs.status.read", GrantScope(jobClasses: ["test"], own: true))])
  }
  let first = try await harness.queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 2, cursor: nil)
  #expect(first.jobs.isEmpty)
  let cursor = try #require(first.nextCursor)
  let second = try await harness.queue.jobs(
    for: Fleet.laptop, state: nil, band: nil, limit: 2, cursor: cursor)
  #expect(second.jobs.map(\.jobID) == [readable].compactMap { $0 })
  #expect(second.nextCursor == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func listingWithoutTheReadGrantIsRefused() async throws {
  let harness = try Harness()
  _ = try await harness.submit()
  try harness.changeRoster { $0.bind(Fleet.laptop, toRoleWith: [grant("jobs.cancel")]) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 10, cursor: nil)
  }
  await expectRejection(.permissionDenied(.unknownSubject)) {
    try await harness.queue.jobs(for: "nobody", state: nil, band: nil, limit: 10, cursor: nil)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func readsWithoutARosterAreRefused() async throws {
  let harness = try Harness(roster: RosterHolder(fleet: try Fleet().fleetTrust))
  await expectRejection(.rosterUnavailable) {
    try await harness.queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 10, cursor: nil)
  }
  await expectRejection(.rosterUnavailable) { try await harness.job(String(repeating: "0", count: 64)) }
}
