import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteSessionClient
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The client's roster: the chain and checkpoint it holds, kept current through the signed directory, and the bound
// past which it opens no session (docs/spec/session.md, "The initiator's roster").

@Test(.timeLimit(.minutes(1))) func theClientLoadsItsChainAndIsStaleUntilACheckpointArrives() throws {
  let scene = try ClientFleet()
  let roster = try scene.clientRoster()
  #expect(roster.held.head.rosterVersion == 2)
  #expect(roster.held.head.contentHash == scene.roster.contentHash)
  #expect(!roster.isFresh(at: Fleet.start))
}

/// A client whose state directory holds no fleet trust, or no roster, does not start.
@Test(.timeLimit(.minutes(1))) func aClientWithoutTrustOrRosterIsRefused() throws {
  let scene = try ClientFleet()
  let identity = try ClientIdentity.load(stateDirectory: scene.directory.path, database: scene.database)
  let untrusted = try TemporaryDirectory()
  let empty = try StateDatabase.open(ClientDatabase.kind, in: untrusted.path, at: Fleet.start)
  #expect(throws: ClientRosterError.trust(.missing(path: FleetTrustFile.path(in: untrusted.path)))) {
    try ClientRoster(
      stateDirectory: untrusted.path, database: empty, identity: identity, clock: scene.clock,
      logger: CapturedLog().logger)
  }
  try scene.fleet.writeTrustFile(in: untrusted.path)
  #expect(throws: ClientRosterError.noRoster) {
    try ClientRoster(
      stateDirectory: untrusted.path, database: empty, identity: identity, clock: scene.clock,
      logger: CapturedLog().logger)
  }
}

/// The client catches up through signed directory requests, each signed by its own key under the newest roster it
/// holds, until it holds the coordinator's current roster and its checkpoint; then it is fresh.
@Test(.timeLimit(.minutes(1))) func theClientCatchesUpThroughTheSignedDirectory() async throws {
  let scene = try ClientFleet()
  let version3 = try scene.changingCoordinator(of: scene.roster) { $0.labels = ["dispatch"] }
  let version4 = try scene.successor(of: version3) { $0.minimumEngineVersion = "0.0.1" }
  let coordinator = DirectoryCoordinator(
    rosters: [scene.fleet.roster, scene.roster, version3, version4],
    checkpoint: try scene.fleet.checkpoint(of: version4))
  let log = CapturedLog()
  let roster = try scene.clientRoster(log: log)
  let held = try await roster.fresh(through: coordinator)
  #expect(held.head.rosterVersion == 4)
  #expect(roster.isFresh(at: scene.clock.unixSeconds))
  let requests = coordinator.directoryRequests
  #expect(requests.count == 1)
  let request = try #require(requests.first)
  #expect(request.header.objectType == .directoryRequest)
  #expect(request.header.signer == .rosterKey(ClientFleet.client))
  #expect(request.header.rosterVersion == 2 && request.header.epoch == 1)
  #expect(request.header.audience == "coordinator")
  #expect(request.header.expiresAt - request.header.issuedAt == 120)
  try scene.clientKey.publicKey.verifyIdentitySignature(of: request)
  #expect(log.entries("roster_adopted").map { $0.metadata["version"] } == ["3", "4"])
  #expect(log.entries("roster_adopted").allSatisfy { $0.metadata["source"] == "directory" })

  // A fresh start loads what was adopted, checkpoint included.
  let restarted = try scene.clientRoster()
  #expect(restarted.held.head.rosterVersion == 4)
  #expect(restarted.isFresh(at: scene.clock.unixSeconds))
}

/// The compiled bound workers apply to work without secrets, measured the same way: the age of the newest checkpoint
/// for the roster held, inclusive.
@Test(.timeLimit(.minutes(1))) func theClientIsFreshWithinTheBoundWorkersApplyToWorkWithoutSecrets()
  async throws
{
  let scene = try ClientFleet()
  let coordinator = DirectoryCoordinator(
    rosters: [scene.fleet.roster, scene.roster], checkpoint: try scene.fleet.checkpoint(of: scene.roster))
  let roster = try scene.clientRoster()
  _ = try await roster.fresh(through: coordinator)
  let bound = RosterStaleness.otherWorkBound
  #expect(roster.isFresh(at: Fleet.start + bound))
  #expect(!roster.isFresh(at: Fleet.start + bound + 1))
}

/// Past the bound the client refreshes first; a directory that brings no newer checkpoint leaves it stale, and it is
/// refused.
@Test(.timeLimit(.minutes(1))) func aStaleClientRefreshesAndIsRefusedWhenTheDirectoryBringsNothingNewer()
  async throws
{
  let scene = try ClientFleet()
  let checkpoint = try scene.fleet.checkpoint(of: scene.roster)
  let coordinator = DirectoryCoordinator(rosters: [scene.fleet.roster, scene.roster], checkpoint: checkpoint)
  let roster = try scene.clientRoster()
  _ = try await roster.fresh(through: coordinator)
  scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  await #expect(throws: ClientFailure.rosterStale) { try await roster.fresh(through: coordinator) }
  #expect(coordinator.directoryRequests.count == 2)

  // A checkpoint signed now makes it fresh again.
  coordinator.state.withLock { $0.checkpoint = try? scene.fleet.checkpoint(of: scene.roster) }
  #expect(try await roster.fresh(through: coordinator).head.rosterVersion == 2)
  #expect(coordinator.directoryRequests.count == 3)
  // Fresh, it asks nothing.
  _ = try await roster.fresh(through: coordinator)
  #expect(coordinator.directoryRequests.count == 3)
}

/// A request refused after its signatures verified carries the rosters, as for an identity behind an epoch: the client
/// adopts them, and asks again under the newest it holds.
@Test(.timeLimit(.minutes(1))) func aRefusedDirectoryRequestThatCarriesRostersIsCaughtUpFrom() async throws {
  let scene = try ClientFleet()
  let version3 = try scene.successor(of: scene.roster) { $0.epoch = 2 }
  let coordinator = DirectoryCoordinator(
    rosters: [scene.fleet.roster, scene.roster, version3],
    checkpoint: try scene.fleet.checkpoint(of: version3))
  coordinator.state.withLock { $0.refusal = (400, "stale_epoch") }
  let roster = try scene.clientRoster()
  try await roster.refresh(through: coordinator)
  #expect(roster.held.head.rosterVersion == 3)
  #expect(roster.held.highestEpochSeen == 2)
  #expect(roster.isFresh(at: scene.clock.unixSeconds))
}

/// A refusal that carries nothing new is the coordinator's answer, reported as it is; an unreachable coordinator is
/// unreachable. Neither changes what is held.
@Test(.timeLimit(.minutes(1))) func aDirectoryRefusalOrOutageChangesNothing() async throws {
  let scene = try ClientFleet()
  let coordinator = DirectoryCoordinator(rosters: [scene.fleet.roster, scene.roster])
  coordinator.state.withLock { $0.refusal = (403, "not_authorized") }
  let roster = try scene.clientRoster()
  let refusal = await #expect(throws: ClientFailure.self) { try await roster.refresh(through: coordinator) }
  #expect(refusal?.reason == "not_authorized")
  coordinator.state.withLock {
    $0.refusal = nil
    $0.unreachable = true
  }
  await #expect(throws: ClientFailure.unreachable) { try await roster.refresh(through: coordinator) }
  #expect(roster.held.head.rosterVersion == 2)
}

/// A roster that does not verify is refused and logged; the client keeps what it held.
@Test(.timeLimit(.minutes(1))) func aRosterThatDoesNotVerifyIsRefusedAndTheHeldOneKept() async throws {
  let scene = try ClientFleet()
  var forged = try scene.successor(of: scene.roster) { $0.minimumEngineVersion = "0.0.1" }.encoded
  forged[forged.count - 1] ^= 0x01
  let coordinator = DirectoryCoordinator(rosters: [scene.fleet.roster, scene.roster])
  coordinator.state.withLock { [forged] in $0.rosters.append(forged) }
  let log = CapturedLog()
  let roster = try scene.clientRoster(log: log)
  try await roster.refresh(through: coordinator)
  #expect(roster.held.head.rosterVersion == 2)
  #expect(log.entries("roster_delivery_refused").first?.metadata["source"] == "directory")
}

/// A client older than a roster asks for stays on the roster it holds and says which versions disagree.
@Test(.timeLimit(.minutes(1))) func aDirectoryRosterForANewerEngineIsRefusedAndBothVersionsAreLogged()
  async throws
{
  let scene = try ClientFleet()
  var next = scene.roster.document
  next.version += 1
  next.previousHash = scene.roster.contentHash
  next.minimumEngineVersion = "999.0.0"
  let newer = try scene.fleet.signByDevelopmentKey(
    .roster, body: scene.fleet.encode(next), audience: RosterVerifier.audience,
    rosterVersion: scene.roster.rosterVersion)
  let coordinator = DirectoryCoordinator(rosters: [scene.fleet.roster, scene.roster])
  coordinator.state.withLock { $0.rosters.append(newer) }
  let log = CapturedLog()
  let roster = try scene.clientRoster(log: log)
  try await roster.refresh(through: coordinator)
  #expect(roster.held.head.rosterVersion == 2)
  let refusal = try #require(log.entries("roster_delivery_refused").first)
  #expect(refusal.metadata["reason"] == "engine_too_old")
  #expect(
    refusal.metadata["detail"]?.description
      == "the roster needs engine 999.0.0 or later; this engine is \(CerebryteVersion.current)")
}

extension CompositePublicKey {
  /// Checks the identity signature of `object` by this key, as the coordinator would.
  func verifyIdentitySignature(of object: SignedObject) throws {
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: object.header.fleetID, audiences: [object.header.audience],
        minimumSuite: .compositeMLDSA65ECDSAP256),
      clock: ManualClock(object.header.issuedAt), replayStore: InMemoryReplayStore())
    _ = try verifier.verify(
      object.encoded, expecting: object.header.objectType,
      signers: OneSigner(key: self, reference: object.header.signer), highestEpochSeen: object.header.epoch)
  }
}

/// A directory of one identity, for checking a signature alone.
private struct OneSigner: SignerDirectory {
  let key: CompositePublicKey
  let reference: SignerReference

  var rosterVersion: UInt64 { .max }
  var rosterContentHash: Data { Data(repeating: 0, count: 32) }
  var acceptedUnderDevelopmentKey: Bool { false }

  func entry(for reference: SignerReference) -> DirectoryEntry? {
    reference == self.reference
      ? DirectoryEntry(identityKey: key, presenceKey: nil, isActive: true, expiresAt: nil) : nil
  }
}
