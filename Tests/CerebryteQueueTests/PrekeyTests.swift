import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// The coordinator holds the newest valid prekey each node published (docs/spec/job-queue.md, "Prekeys"), names it
// in the node's heartbeat replies, and drops it once it expires, its node stops being active or the epoch rises.

private func uniqueID(of object: Data) throws -> UUID { try SignedObject(parsing: object).header.uniqueID }

/// A queue holding the fleet's genesis roster as published, so successors can be published after it.
private func publishedHarness() async throws -> Harness {
  let harness = try Harness(published: false)
  _ = try await harness.queue.publishRoster(harness.fleet.roster.encoded)
  return harness
}

private func heldPrekeyID(of node: String = Fleet.mac, in harness: Harness) async throws -> UUID? {
  try await harness.queue.heartbeat(try harness.fleet.heartbeat(by: node)).prekeyID
}

@Test(.timeLimit(.minutes(1))) func aPublishedPrekeyIsHeldAndNamedInItsNodesHeartbeatReplies() async throws {
  let harness = try Harness()
  let prekey = try harness.fleet.publishedPrekey()
  let publication = try await harness.queue.publishPrekey(prekey)
  #expect(publication.published == (try uniqueID(of: prekey)))
  #expect(publication.held.node == Fleet.mac)
  #expect(publication.held.prekeyID == publication.published)
  #expect(publication.held.expiresAt == Fleet.start + PrekeyVerifier.maximumLifetime)
  #expect(publication.held.encoded == prekey)
  #expect(try await heldPrekeyID(in: harness) == publication.published)
  // Another node holds none.
  #expect(try await heldPrekeyID(of: Fleet.otherMac, in: harness) == nil)
}

/// The same prekey sent again, as a worker does when it cannot tell whether it arrived, is answered the same.
@Test(.timeLimit(.minutes(1))) func theSamePrekeyPublishedAgainIsAnsweredTheSame() async throws {
  let harness = try Harness()
  let prekey = try harness.fleet.publishedPrekey()
  let first = try await harness.queue.publishPrekey(prekey)
  harness.clock.advance(by: 30)
  #expect(try await harness.queue.publishPrekey(prekey) == first)
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 1)
}

/// A worker that rotated publishes the newer prekey; an older one arriving late leaves the newer held.
@Test(.timeLimit(.minutes(1))) func anOlderPrekeyAfterANewerOneLeavesTheNewerHeld() async throws {
  let harness = try Harness()
  let older = try harness.fleet.publishedPrekey(issuedAt: Fleet.start - 60)
  let newer = try harness.fleet.publishedPrekey(issuedAt: Fleet.start)
  _ = try await harness.queue.publishPrekey(older)
  let rotated = try await harness.queue.publishPrekey(newer)
  #expect(rotated.held.prekeyID == (try uniqueID(of: newer)))
  let late = try await harness.queue.publishPrekey(
    try harness.fleet.publishedPrekey(issuedAt: Fleet.start - 30))
  #expect(late.held == rotated.held)
  #expect(late.published != rotated.held.prekeyID)
  #expect(try await heldPrekeyID(in: harness) == rotated.held.prekeyID)
}

@Test(.timeLimit(.minutes(1))) func aPrekeyIsRefusedUnlessItsOwnNodeSignedItForTheFleet() async throws {
  let harness = try Harness()
  let fleet = harness.fleet
  let key = try Fleet.prekeyKey(for: Fleet.mac)
  let body = try fleet.encode(PrekeyBody(publicKey: key.publicKeyRepresentation))
  let refused: [(QueueRejection, Data)] = [
    // Only a node publishes a prekey.
    (.wrongIdentityKind, try fleet.prekey(for: Fleet.laptop, key: key)),
    (.object(.developmentSignerNotAccepted), try fleet.signByDevelopmentKey(.prekey, body: body)),
    // A prekey is for every member of the fleet, as long as two days at most.
    (
      .object(.wrongAudience),
      try fleet.sign(.prekey, body: body, by: Fleet.mac, lifetime: 3600, audience: "coordinator")
    ),
    (
      .object(.lifetimeTooLong),
      try fleet.publishedPrekey(lifetime: PrekeyVerifier.maximumLifetime + 1)
    ),
    (.object(.expired), try fleet.publishedPrekey(issuedAt: Fleet.start - 3_600, lifetime: 3_000)),
    (.object(.wrongFleet), try fleet.sign(.prekey, body: body, by: Fleet.mac, fleetID: Fleet.otherFleetID)),
    // The body is one public key a box can be sealed to.
    (
      .prekey(.invalidPublicKey),
      try fleet.sign(
        .prekey, body: try fleet.encode(PrekeyBody(publicKey: Data(count: 32))), by: Fleet.mac,
        audience: RosterVerifier.audience)
    ),
    (
      .body(.unknownField),
      try fleet.sign(
        .prekey, body: Data(#"{"public_key":"","extra":1}"#.utf8), by: Fleet.mac,
        audience: RosterVerifier.audience)
    ),
  ]
  for (expected, object) in refused {
    await expectRejection(expected) { try await harness.queue.publishPrekey(object) }
  }
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 0)
}

/// A presence signature proves nothing a prekey needs: refused as every verifier of prekeys refuses it, even from
/// a node the roster gives a presence key.
@Test(.timeLimit(.minutes(1))) func aPresenceSignedPrekeyIsRefused() async throws {
  let harness = try await publishedHarness()
  let fleet = harness.fleet
  let presenceKey = try SoftwareCompositeSigningKey()
  let withPresence = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].presenceKey = RosterPublicKey(
        publicKey: presenceKey.publicKey.rawRepresentation,
        protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware))
    }
  }
  _ = try await harness.queue.publishRoster(withPresence.encoded)
  let body = try fleet.encode(
    PrekeyBody(publicKey: try Fleet.prekeyKey(for: Fleet.mac).publicKeyRepresentation))
  let signed = try fleet.sign(
    .prekey, body: body, by: Fleet.mac, audience: RosterVerifier.audience, rosterVersion: 2,
    presenceKey: presenceKey)
  await expectRejection(.prekey(.signersNotAuthorized)) { try await harness.queue.publishPrekey(signed) }
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 0)
}

@Test(.timeLimit(.minutes(1))) func aPrekeyCheckedUnderAnOlderRosterIsRefusedUnspent() async throws {
  let harness = try Harness()
  let prekey = try harness.fleet.publishedPrekey()
  let request = try harness.checked(
    prekey, as: .prekey, body: PrekeyBody.self, audience: RosterVerifier.audience,
    maximumLifetimes: [.prekey: PrekeyVerifier.maximumLifetime])
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await harness.queue.publishPrekey(request)
  }
  #expect(try harness.requestRows() == before)
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 0)
  #expect(try await harness.queue.publishPrekey(prekey).published == (try uniqueID(of: prekey)))
}

// MARK: - Drops

/// Served until the end of the second 120 s past its expiry, as a check at receipt takes it; dropped at the next
/// sweep after.
@Test(.timeLimit(.minutes(1))) func anExpiredPrekeyIsDroppedAndNoted() async throws {
  let harness = try Harness()
  let prekey = try harness.fleet.publishedPrekey(lifetime: 3_600)
  let id = try await harness.queue.publishPrekey(prekey).published
  try await harness.sweep(after: 3_600 + 120)
  #expect(try await heldPrekeyID(in: harness) == id)
  #expect(harness.notices.all.isEmpty)
  try await harness.sweep(after: 1)
  #expect(try await heldPrekeyID(in: harness) == nil)
  #expect(harness.notices.all == [.prekeyDropped(node: Fleet.mac, prekeyID: id, reason: .expired)])
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 0)
}

@Test(.timeLimit(.minutes(1))) func aRosterThatRaisesTheEpochDropsEveryPrekey() async throws {
  let harness = try await publishedHarness()
  let mac = try await harness.queue.publishPrekey(try harness.fleet.publishedPrekey()).published
  let linux = try await harness.queue.publishPrekey(try harness.fleet.publishedPrekey(for: Fleet.linux))
    .published
  let raised = try harness.fleet.successor(of: harness.fleet.roster) { $0.epoch = 2 }
  _ = try await harness.queue.publishRoster(raised.encoded)
  #expect(
    harness.notices.all == [
      .prekeyDropped(node: Fleet.linux, prekeyID: linux, reason: .epochRaised),
      .prekeyDropped(node: Fleet.mac, prekeyID: mac, reason: .epochRaised),
    ])
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 0)
  // A prekey signed under the new epoch is held again.
  let renewed = try harness.fleet.publishedPrekey(epoch: 2, rosterVersion: 2)
  #expect(try await harness.queue.publishPrekey(renewed).held.epoch == 2)
}

@Test(.timeLimit(.minutes(1))) func aSuspendedNodesPrekeyIsDropped() async throws {
  let harness = try await publishedHarness()
  let mac = try await harness.queue.publishPrekey(try harness.fleet.publishedPrekey()).published
  _ = try await harness.queue.publishPrekey(try harness.fleet.publishedPrekey(for: Fleet.linux))
  let suspended = try harness.fleet.successor(of: harness.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].status = .suspended
    }
  }
  _ = try await harness.queue.publishRoster(suspended.encoded)
  #expect(harness.notices.all == [.prekeyDropped(node: Fleet.mac, prekeyID: mac, reason: .nodeNotActive)])
  #expect(try harness.scalar("SELECT count(*) FROM node_prekeys") == 1)
}

/// A node whose identity expires loses its prekey at the next sweep, though the prekey itself is still valid.
@Test(.timeLimit(.minutes(1))) func aPrekeyIsDroppedWhenItsNodeExpires() async throws {
  let harness = try await publishedHarness()
  let expiring = try harness.fleet.successor(of: harness.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].expires = Fleet.start + 600
    }
  }
  _ = try await harness.queue.publishRoster(expiring.encoded)
  let mac = try await harness.queue.publishPrekey(try harness.fleet.publishedPrekey(rosterVersion: 2))
    .published
  try await harness.sweep(after: 599)
  #expect(harness.notices.all.isEmpty)
  try await harness.sweep(after: 2)
  #expect(harness.notices.all == [.prekeyDropped(node: Fleet.mac, prekeyID: mac, reason: .nodeNotActive)])
}

// MARK: - Alerts

private func prekeyAlerts(in harness: Harness) -> [QueueAlert] {
  harness.alerts.everything.filter { if case .nodeWithoutPrekey = $0 { true } else { false } }
}

extension Harness {
  /// `node` heartbeats and the sweep runs `seconds` later, `times` times over.
  func staysAlive(
    _ node: String = Fleet.mac, rosterVersion: UInt64 = 1, sweepingEvery seconds: TimeInterval = 15,
    times: Int = 1
  ) async throws {
    for _ in 0..<times {
      _ = try await queue.heartbeat(try fleet.heartbeat(by: node, rosterVersion: rosterVersion))
      try await sweep(after: seconds)
    }
  }
}

/// An alive node that may run jobs and holds no valid prekey for two heartbeat intervals is raised once, and again
/// only after it held one in between.
@Test(.timeLimit(.minutes(1))) func anAliveNodeWithoutAPrekeyIsRaisedOnce() async throws {
  let harness = try Harness()
  try await harness.staysAlive(sweepingEvery: 0)
  try await harness.staysAlive(sweepingEvery: 29)
  #expect(prekeyAlerts(in: harness).isEmpty)
  try await harness.staysAlive(sweepingEvery: 1)
  #expect(prekeyAlerts(in: harness) == [.nodeWithoutPrekey(node: Fleet.mac, missingSeconds: 30)])
  try await harness.staysAlive(times: 4)
  #expect(prekeyAlerts(in: harness).count == 1)

  // Held, then expired: a new occurrence. Served through 120 s past its expiry.
  _ = try await harness.queue.publishPrekey(
    try harness.fleet.publishedPrekey(issuedAt: harness.clock.unixSeconds, lifetime: 30))
  try await harness.staysAlive(times: 10)
  #expect(prekeyAlerts(in: harness).count == 1)
  try await harness.staysAlive(times: 2)
  #expect(prekeyAlerts(in: harness).count == 1)
  try await harness.staysAlive(times: 1)
  #expect(prekeyAlerts(in: harness).count == 2)
}

/// The time before `node_without_prekey` is the one the queue was opened with: neither the default's 30 s nor a
/// shorter wait raises it early, and it is raised at exactly the configured wait.
@Test(.timeLimit(.minutes(1))) func aNodeWithoutAPrekeyIsRaisedAfterTheConfiguredWait() async throws {
  let harness = try Harness(nodeWithoutPrekeyAfter: 90)
  try await harness.staysAlive(sweepingEvery: 0)
  try await harness.staysAlive(sweepingEvery: 60)
  try await harness.staysAlive(sweepingEvery: 29)
  #expect(prekeyAlerts(in: harness).isEmpty)
  try await harness.staysAlive(sweepingEvery: 1)
  #expect(prekeyAlerts(in: harness) == [.nodeWithoutPrekey(node: Fleet.mac, missingSeconds: 90)])
}

@Test(.timeLimit(.minutes(1))) func theNodeWithoutPrekeyWaitDefaultsToTwoHeartbeatIntervals() {
  #expect(JobQueue.defaultNodeWithoutPrekeyAfter == 30)
  #expect(JobQueue.defaultNodeWithoutPrekeyAfter == 2 * JobObjects.heartbeatInterval)
  #expect(JobQueue.nodeWithoutPrekeyAfterRange == 30...3_600)
}

/// A node that is not alive, or may not run jobs, is never raised.
@Test(.timeLimit(.minutes(1))) func onlyAliveNodesThatMayRunJobsAreRaisedForAMissingPrekey() async throws {
  let harness = try await publishedHarness()
  let heartbeatOnly = try harness.fleet.successor(of: harness.fleet.roster) { document in
    document.roles.append(
      RosterRole(
        name: "heartbeat-only", builtin: false,
        grants: [Grant(permission: "node.heartbeat", scope: GrantScope(), condition: .none)]))
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].bindings = [RoleBinding(role: "heartbeat-only", scope: nil, expires: nil)]
    }
  }
  _ = try await harness.queue.publishRoster(heartbeatOnly.encoded)
  // The mac falls silent holding a prekey that lapses only after the mac is suspect.
  _ = try await harness.queue.publishPrekey(
    try harness.fleet.publishedPrekey(issuedAt: harness.clock.unixSeconds, lifetime: 1, rosterVersion: 2))
  try await harness.staysAlive(Fleet.mac, rosterVersion: 2, sweepingEvery: 0)
  try await harness.staysAlive(Fleet.linux, rosterVersion: 2, times: 16)
  // Only the drop: the nodes here are never measured, which is noticed too.
  #expect(harness.notices.all.filter { if case .prekeyDropped = $0 { true } else { false } }.count == 1)
  #expect(prekeyAlerts(in: harness).isEmpty)
}

/// The coordinator's identity, a node that routes, is never raised for a missing prekey, even were it to heartbeat:
/// routing is not running jobs.
@Test(.timeLimit(.minutes(1))) func aNodeThatRoutesIsNeverRaisedForAMissingPrekey() async throws {
  let harness = try await publishedHarness()
  let routing = try harness.fleet.successor(of: harness.fleet.roster) { document in
    document.roles.append(
      RosterRole(
        name: "heartbeat-only", builtin: false,
        grants: [Grant(permission: "node.heartbeat", scope: GrantScope(), condition: .none)]))
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].bindings = ["coordinator", "heartbeat-only"].map {
        RoleBinding(role: $0, scope: nil, expires: nil)
      }
    }
  }
  _ = try await harness.queue.publishRoster(routing.encoded)
  try await harness.staysAlive(Fleet.linux, rosterVersion: 2, times: 16)
  #expect(prekeyAlerts(in: harness).isEmpty)
}

// MARK: - Sealing checks

private func sealingAlerts(in harness: Harness) -> [QueueAlert] {
  harness.alerts.everything.filter { if case .sealingCheckFailed = $0 { true } else { false } }
}

private func blockPrekeyDrops(in harness: Harness) throws {
  try harness.database.withConnection { connection in
    try connection.run(
      "CREATE TEMP TRIGGER no_drop BEFORE DELETE ON node_prekeys BEGIN SELECT RAISE(ABORT, 'no drop'); END")
  }
}

/// A failed sealing check is raised once until it next succeeds, and counted every time. It holds up neither the
/// sweep's own work nor a roster's adoption; once the store recovers, the next sweep runs it again.
@Test(.timeLimit(.minutes(1))) func aFailedPrekeyDropHoldsUpNeitherTheSweepNorARoster() async throws {
  let harness = try await publishedHarness()
  let id = try await harness.queue.publishPrekey(try harness.fleet.publishedPrekey(lifetime: 3_600)).published
  _ = try await harness.submit()
  _ = try await harness.offer()
  try blockPrekeyDrops(in: harness)
  try await harness.sweep(after: 3_600 + 121)
  // The node went silent, so its offer was abandoned, in the same sweep.
  #expect(try harness.scalar("SELECT count(*) FROM attempts WHERE state = 'abandoned'") == 1)
  let failed = QueueAlert.sealingCheckFailed(check: .dropPrekeys, reason: "store_unavailable")
  #expect(sealingAlerts(in: harness) == [failed])
  let raised = try harness.fleet.successor(of: harness.fleet.roster) { $0.epoch = 2 }
  #expect(try await harness.queue.publishRoster(raised.encoded).adopted?.contentHash == raised.contentHash)
  #expect(sealingAlerts(in: harness) == [failed])
  #expect(
    harness.queue.metrics.series(MetricCatalog.sealingChecksFailedTotal) == [["check": "drop_prekeys"]: 2])
  try harness.database.withConnection { try $0.run("DROP TRIGGER no_drop") }
  try await harness.sweep(after: 1)
  #expect(harness.notices.all.last == .prekeyDropped(node: Fleet.mac, prekeyID: id, reason: .epochRaised))
  // Succeeded: a later failure is raised again.
  _ = try await harness.queue.publishPrekey(
    try harness.fleet.publishedPrekey(
      issuedAt: harness.clock.unixSeconds, lifetime: 3_600, epoch: 2, rosterVersion: 2))
  try blockPrekeyDrops(in: harness)
  try await harness.sweep(after: 3_600 + 121)
  #expect(sealingAlerts(in: harness) == [failed, failed])
  #expect(
    harness.queue.metrics.series(MetricCatalog.sealingChecksFailedTotal) == [["check": "drop_prekeys"]: 3])
}

/// A coordinator whose prekey drop fails at start still starts, holding its roster.
@Test(.timeLimit(.minutes(1))) func aFailedPrekeyDropAtStartDoesNotStopTheCoordinator() async throws {
  let harness = try await publishedHarness()
  _ = try await harness.queue.publishPrekey(try harness.fleet.publishedPrekey(lifetime: 3_600))
  try blockPrekeyDrops(in: harness)
  harness.clock.advance(by: 3_600 + 121)
  #expect(try await harness.queue.loadRoster().held?.head.rosterVersion == 1)
  #expect(
    sealingAlerts(in: harness) == [.sealingCheckFailed(check: .dropPrekeys, reason: "store_unavailable")])
}

/// A submit is answered as committed even if the check that follows it fails.
@Test(.timeLimit(.minutes(1))) func aCommittedSubmitIsAnsweredWhateverTheCheckAfterIt() async throws {
  let harness = try await publishedHarness()
  try harness.database.withConnection { connection in
    try connection.run(
      """
      CREATE TEMP TRIGGER garble AFTER INSERT ON jobs
      BEGIN UPDATE jobs SET node_labels = 'not json' WHERE job_id = NEW.job_id; END
      """)
  }
  _ = try await harness.submit()
  #expect(
    sealingAlerts(in: harness) == [
      .sealingCheckFailed(check: .jobsWithoutRecipient, reason: "store_unavailable")
    ])
  #expect(
    harness.queue.metrics.series(MetricCatalog.sealingChecksFailedTotal) == [
      ["check": "jobs_without_recipient"]: 1
    ])
}
