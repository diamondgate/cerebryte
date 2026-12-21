import CerebryteJobs
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteProtocol
@testable import CerebryteQueue

// The coordinator reads only a payload's box header (docs/spec/job-queue.md, "Recipients"): a payload that is not
// a box, or whose header does not parse, is refused at submit; a sealed job's recipients are kept with it.

/// A cleartext payload is refused as `payload_not_sealed`, and a payload that begins as a box but does not parse as
/// `invalid_sealed_payload`. Nothing is queued and the object is not spent: once sealed, the same unique id goes in.
@Test(.timeLimit(.minutes(1))) func aPayloadThatIsNotASealedBoxIsRefusedAtSubmit() async throws {
  let harness = try Harness()
  let fleet = harness.fleet
  await expectRejection(.sealedPayload(.notSealed)) {
    try await harness.queue.submit(try fleet.cleartextJobSpec())
  }
  let uniqueID = SignedObjectHeader.newUniqueID()
  let truncated = try fleet.sealed(
    Data("echo hello".utf8), to: [Fleet.mac], by: Fleet.laptop, uniqueID: uniqueID
  )
  .dropLast()
  let malformed = try fleet.sign(
    .jobSpec, body: fleet.encode(JobSpecBody(schedule: Fleet.defaultSchedule, payload: Data(truncated))),
    by: Fleet.laptop, lifetime: 3600, uniqueID: uniqueID)
  await expectRejection(.sealedPayload(.box(.invalidSealedPayload))) {
    try await harness.queue.submit(malformed)
  }
  // Only a box's version is told apart: anything else, an empty payload included, was never sealed.
  for payload in [Data(), Data([0x00]), Data([0x00, 0x02, 0x01]), Data("{}".utf8)] {
    let spec = try fleet.sign(
      .jobSpec, body: fleet.encode(JobSpecBody(schedule: Fleet.defaultSchedule, payload: payload)),
      by: Fleet.laptop, lifetime: 3600)
    await expectRejection(.sealedPayload(.notSealed)) { try await harness.queue.submit(spec) }
  }
  #expect(try harness.scalar("SELECT count(*) FROM jobs") == 0)
  #expect(try harness.scalar("SELECT count(*) FROM job_recipients") == 0)
  #expect(QueueRejection.sealedPayload(.notSealed).reason == "payload_not_sealed")
  #expect(QueueRejection.sealedPayload(.box(.invalidSealedPayload)).reason == "invalid_sealed_payload")
  _ = try await harness.submit(try fleet.jobSpec(sealedTo: [Fleet.mac], uniqueID: uniqueID))
}

/// A job none of whose recipients could be offered it raises `job_without_recipient` once and is counted while it
/// waits; a job one recipient could take raises nothing.
@Test(.timeLimit(.minutes(1))) func aJobNobodyCanOpenIsAcceptedCountedAndRaisedOnce() async throws {
  let harness = try Harness(published: false)
  _ = try await harness.queue.publishRoster(harness.fleet.roster.encoded)
  _ = try await harness.queue.publishRoster(
    try harness.fleet.successor(of: harness.fleet.roster) { document in
      document.update(Fleet.linux) { $0.status = .suspended }
    }.encoded)
  _ = try await harness.submit(try harness.fleet.jobSpec(sealedTo: [Fleet.mac, Fleet.linux]))
  #expect(withoutRecipient(harness.alerts).isEmpty)
  let stranded = try await harness.submit(try harness.fleet.jobSpec(sealedTo: [Fleet.linux]))
  #expect(withoutRecipient(harness.alerts) == [stranded.jobID])
  #expect(await harness.queue.jobsWithoutRecipient.count == 1)
  try await harness.sweep(after: 1)
  #expect(withoutRecipient(harness.alerts) == [stranded.jobID])
  #expect(await harness.queue.jobsWithoutRecipient.count == 1)
  // Its spec expires, and it is no longer counted.
  try await harness.sweep(after: 3600 + 121)
  #expect(await harness.queue.jobsWithoutRecipient.isEmpty)
}

/// A box naming only identities that are not nodes, as a hostile submitter might seal one, is never offered: it is
/// raised as `job_without_recipient` at submit. A roster cannot give such an identity capacity caps or
/// `node.jobs.run`, and eligibility asks for the kind as well.
@Test(.timeLimit(.minutes(1))) func aJobSealedOnlyToIdentitiesThatAreNotNodesIsRaised() async throws {
  let harness = try Harness()
  let fleet = harness.fleet
  let key = try fleet.standingPrekey(for: Fleet.mac).recipient
  let uniqueID = SignedObjectHeader.newUniqueID()
  let box = try SealedBox.seal(
    Data("echo hello".utf8),
    to: [Fleet.agent, Fleet.laptop].map {
      SealRecipient(id: $0, prekeyID: key.prekeyID, publicKey: key.publicKey)
    },
    binding: JobPayloadSeal.binding(
      fleetID: Fleet.fleetID, signer: .rosterKey(Fleet.laptop), uniqueID: uniqueID))
  let job = try await harness.submit(
    try fleet.sign(
      .jobSpec, body: fleet.encode(JobSpecBody(schedule: Fleet.defaultSchedule, payload: box)),
      by: Fleet.laptop,
      lifetime: 3600, uniqueID: uniqueID))
  #expect(withoutRecipient(harness.alerts) == [job.jobID])
  for identity in [Fleet.agent, Fleet.laptop] {
    #expect(NodeEligibility(identity, under: fleet.roster, at: harness.clock.unixSeconds) == nil)
  }
}

/// A job whose only recipient refused it, and so is excluded from it, is raised once the sweep finds it.
@Test(.timeLimit(.minutes(1))) func aJobItsOnlyRecipientRefusedIsRaised() async throws {
  let harness = try Harness()
  _ = try await harness.submit(try harness.fleet.jobSpec(sealedTo: [Fleet.mac]))
  let offer = try await harness.offer(to: Fleet.mac)
  try await harness.report(offer, .refused)
  #expect(withoutRecipient(harness.alerts).isEmpty)
  try await harness.sweep(after: 1)
  #expect(withoutRecipient(harness.alerts) == [offer.jobID])
}

/// A job whose only recipient refused it for its clock is raised only once those refusals exclude the recipient.
@Test(.timeLimit(.minutes(1))) func aJobItsOnlyRecipientRefusedForItsClockIsRaisedAtTheThreshold()
  async throws
{
  let harness = try Harness()
  _ = try await harness.submit(try harness.fleet.jobSpec(sealedTo: [Fleet.mac]))
  for refusals in 1...JobQueue.defaultClockRefusalsExclusionThreshold {
    let offer = try await harness.offer(to: Fleet.mac)
    _ = try await harness.queue.report(
      try harness.fleet.result(
        offer.jobID, attempt: offer.attempt, outcome: .refused, reason: ResultBody.clockRefusedReason),
      jobID: offer.jobID, attempt: offer.attempt)
    try await harness.sweep(after: 1)
    let excluded = refusals == JobQueue.defaultClockRefusalsExclusionThreshold
    #expect(withoutRecipient(harness.alerts) == (excluded ? [offer.jobID] : []))
  }
}

/// Whether placement could offer a job to a recipient follows the roster: activity, kind, caps, labels and grant.
@Test(.timeLimit(.minutes(1))) func aRecipientCouldBeOfferedTheJobOnlyAsPlacementWould() async throws {
  let harness = try Harness()
  let job = try await harness.submit(
    try harness.fleet.jobSpec(
      schedule: Schedule(
        jobClass: "build", nodeLabels: ["macos"], resources: ResourceRequest(memoryBytes: 1 << 30),
        retrySafety: .idempotent, maxRuntimeSeconds: 60)))
  let jobID = try #require(Data(lowercaseHex: job.jobID, count: 32))
  let row = try #require(try harness.database.withConnection { try $0.job(jobID) })
  let roster = harness.fleet.roster
  let now = harness.clock.unixSeconds
  let labeled = Set(roster.document.identities.filter { $0.labels.contains("macos") }.map(\.id))
  for node in [Fleet.mac, Fleet.otherMac, Fleet.linux, Fleet.vault, Fleet.laptop, "stranger"] {
    #expect(
      (NodeEligibility(node, under: roster, at: now)?.allows(row) ?? false) == labeled.contains(node),
      "\(node)")
  }
}

private func withoutRecipient(_ alerts: AlertLog) -> [String] {
  alerts.everything.compactMap {
    if case .jobWithoutRecipient(let jobID) = $0 { return jobID }
    return nil
  }
}
