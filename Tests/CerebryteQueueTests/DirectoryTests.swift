import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A signed directory request is answered with the rosters newer than the requester's and the newest valid prekey
// of every active node (docs/spec/job-queue.md, "The directory").

/// A coordinator holding the fleet's roster chain up to `count`, each published in turn.
private func directoryHarness(rosters count: Int = 1) async throws -> (Harness, [VerifiedRoster]) {
  let harness = try Harness(published: false)
  var rosters = [harness.fleet.roster]
  while rosters.count < count {
    let version = rosters.count + 1
    rosters.append(
      try harness.fleet.successor(of: rosters[rosters.count - 1]) {
        $0.minimumEngineVersion = "0.1.\(version)"
      })
  }
  for roster in rosters { _ = try await harness.queue.publishRoster(roster.encoded) }
  return (harness, rosters)
}

@Test(.timeLimit(.minutes(1))) func aDirectoryRequestIsAnsweredWithNewerRostersAndEveryValidPrekey()
  async throws
{
  let (harness, rosters) = try await directoryHarness(rosters: 2)
  let fleet = harness.fleet
  let checkpoint = try fleet.checkpoint(of: rosters[1])
  _ = try await harness.queue.publishCheckpoint(checkpoint)
  let mac = try fleet.publishedPrekey(rosterVersion: 2)
  let linux = try fleet.publishedPrekey(for: Fleet.linux, rosterVersion: 2)
  let lapsing = try fleet.publishedPrekey(
    for: Fleet.otherMac, issuedAt: harness.clock.unixSeconds, lifetime: 60, rosterVersion: 2)
  for prekey in [mac, linux, lapsing] { _ = try await harness.queue.publishPrekey(prekey) }
  harness.clock.advance(by: 181)

  let directory = try await harness.queue.readDirectory(try fleet.directoryRequest(rosterVersion: 1))
  #expect(
    directory.roster
      == RosterDelivery(rosters: [rosters[1].encoded], rosterVersion: 2, checkpoint: checkpoint))
  // Ordered by node id; the lapsed prekey is no longer served, though not yet swept.
  #expect(directory.prekeys.map(\.encoded) == [linux, mac])
  // An up-to-date requester gets no rosters.
  let current = try await harness.queue.readDirectory(try fleet.directoryRequest(rosterVersion: 2))
  #expect(current.roster.rosters.isEmpty)
  #expect(harness.queue.metrics.series(MetricCatalog.directoryRequestsTotal) == [["result": "accepted"]: 2])
}

/// Any active identity holding `roster.read` reads it: nodes, operator devices, agents and client devices alike.
@Test(.timeLimit(.minutes(1))) func everyKindOfIdentityMayReadTheDirectory() async throws {
  let harness = try Harness()
  for reader in [Fleet.mac, Fleet.laptop, Fleet.agent, Fleet.phone] {
    #expect(
      try await harness.queue.readDirectory(try harness.fleet.directoryRequest(by: reader)).prekeys.isEmpty)
  }
}

/// A new identity signs under version 0 and epoch 0. Once the fleet's epoch has risen, it is refused as
/// `stale_epoch` after its signatures verified, and the refusal carries the chain from version 1.
@Test(.timeLimit(.minutes(1))) func aNewIdentityCatchesUpFromVersionZero() async throws {
  let (harness, _) = try await directoryHarness()
  let raised = try harness.fleet.successor(of: harness.fleet.roster) { $0.epoch = 2 }
  _ = try await harness.queue.publishRoster(raised.encoded)
  let behind = try harness.fleet.directoryRequest(epoch: 0, rosterVersion: 0)
  await expectRejection(.object(.staleEpoch)) { try await harness.queue.readDirectory(behind) }
  #expect(
    await harness.queue.delivery(forRefused: behind, .object(.staleEpoch))
      == RosterDelivery(
        rosters: [harness.fleet.roster.encoded, raised.encoded], rosterVersion: 2, checkpoint: nil))
  // Caught up, it asks again under the current roster.
  let caughtUp = try await harness.queue.readDirectory(
    try harness.fleet.directoryRequest(epoch: 2, rosterVersion: 2))
  #expect(caughtUp.roster.rosterVersion == 2)
  // One whose signatures do not verify is told nothing.
  let forged = try harness.fleet.sign(
    .directoryRequest, body: Data("{}".utf8), by: Fleet.laptop, epoch: 0, rosterVersion: 0,
    signingKey: SoftwareCompositeSigningKey())
  await expectRejection(.object(.invalidSignature)) { try await harness.queue.readDirectory(forged) }
  #expect(await harness.queue.delivery(forRefused: forged, .object(.invalidSignature)) == nil)
}

/// A directory request is recorded: a captured one is refused when sent again.
@Test(.timeLimit(.minutes(1))) func aDirectoryRequestIsAnsweredOnce() async throws {
  let harness = try Harness()
  let request = try harness.fleet.directoryRequest()
  _ = try await harness.queue.readDirectory(request)
  await expectRejection(.object(.replayed)) { try await harness.queue.readDirectory(request) }
  #expect(
    harness.queue.metrics.series(MetricCatalog.directoryRequestsTotal) == [
      ["result": "accepted"]: 1, ["result": "refused"]: 1,
    ])
}

/// Without `roster.read` an identity is refused, and is sent no roster with the refusal.
@Test(.timeLimit(.minutes(1))) func anIdentityWithoutRosterReadIsRefusedWithoutRosters() async throws {
  let (harness, _) = try await directoryHarness()
  let withoutRead = try harness.fleet.successor(of: harness.fleet.roster) { document in
    for index in document.roles.indices where document.roles[index].name == "operator-submit" {
      document.roles[index].grants.removeAll { $0.permission == Permission.rosterRead.name }
    }
  }
  _ = try await harness.queue.publishRoster(withoutRead.encoded)
  let request = try harness.fleet.directoryRequest(rosterVersion: 2)
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.readDirectory(request)
  }
  #expect(await harness.queue.delivery(forRefused: request, .permissionDenied(.permissionNotGranted)) == nil)
}

@Test(.timeLimit(.minutes(1))) func aDirectoryRequestIsCheckedAsAnyRequestToTheCoordinator() async throws {
  let harness = try Harness()
  let fleet = harness.fleet
  let refused: [(QueueRejection, Data)] = [
    (.object(.lifetimeTooLong), try fleet.directoryRequest(lifetime: 121)),
    (
      .object(.wrongAudience),
      try fleet.sign(.directoryRequest, body: Data("{}".utf8), by: Fleet.laptop, audience: "fleet")
    ),
    (
      .body(.unknownField),
      try fleet.sign(.directoryRequest, body: Data(#"{"after":1}"#.utf8), by: Fleet.laptop)
    ),
    (.object(.unexpectedObjectType), try fleet.heartbeat()),
  ]
  for (expected, object) in refused {
    await expectRejection(expected) { try await harness.queue.readDirectory(object) }
  }
  #expect(try await harness.queue.readDirectory(try fleet.directoryRequest(lifetime: 120)).prekeys.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aDirectoryRequestCheckedUnderAnOlderRosterIsRefusedUnspent() async throws
{
  let harness = try Harness()
  let object = try harness.fleet.directoryRequest()
  let request = try harness.checked(
    object, as: .directoryRequest, from: JobQueue.directoryReaders, body: DirectoryRequestBody.self,
    maximumLifetimes: [.directoryRequest: JobQueue.directoryRequestLifetime])
  let before = try harness.requestRows()
  try harness.landNextRoster()
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await harness.queue.readDirectory(request, admission: nil)
  }
  #expect(try harness.requestRows() == before)
  #expect(try await harness.queue.readDirectory(object).roster.rosterVersion == 2)
}
