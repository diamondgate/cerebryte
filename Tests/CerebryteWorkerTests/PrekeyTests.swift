import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

// The worker makes its prekeys, keeps their private halves in owner-only files, publishes them, rotates them and
// deletes them (docs/spec/worker.md, "Prekeys").

extension ScriptedTransport {
  /// The next prekey publication.
  func nextPublication() async throws -> ScriptedRequest {
    try await next {
      if case .publishPrekey = $0 { return true }
      return false
    }
  }

  var hasPendingPublication: Bool {
    hasPending {
      if case .publishPrekey = $0 { return true }
      return false
    }
  }
}

/// A worker setup whose state directory holds no prekey yet.
private func setupWithoutPrekey() throws -> EngineSetup { try EngineSetup(installPrekey: false) }

/// Checks `object` as a submitter would, against the fleet's roster `roster`.
private func verified(_ object: Data, by fleet: Fleet, under roster: VerifiedRoster? = nil) throws
  -> VerifiedPrekey
{
  try PrekeyVerifier(
    roster: roster ?? fleet.roster, highestEpochSeen: (roster ?? fleet.roster).document.epoch,
    clock: fleet.clock
  ).check(object)
}

@Test(.timeLimit(.minutes(1))) func aWorkerMakesAPrekeyOnceItHoldsARosterAndPublishesIt() async throws {
  let setup = try setupWithoutPrekey()
  let engine = try setup.engine()
  #expect(await engine.prekeysHeld == 0)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let publication = try await setup.transport.nextPublication()
  let prekey = try verified(publication.request.object, by: setup.fleet)
  #expect(prekey.node == Fleet.mac)
  #expect(prekey.expiresAt - prekey.issuedAt == PrekeyVerifier.maximumLifetime)
  #expect(await engine.currentPrekey?.id == prekey.prekeyID)
  // Kept before it is published: an owner-only file in an owner-only directory, named by its id.
  let path = setup.prekeyFiles.path(of: prekey.prekeyID)
  #expect(try setup.stateDirectory.mode(of: setup.prekeyFiles.directory) == 0o700)
  #expect(try setup.stateDirectory.mode(of: path) == 0o600)
  #expect(setup.log.entries("prekey_created").count == 1)

  publication.answer(.prekeyHeld(prekey.prekeyID))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
  #expect(
    try setup.database.withConnection { try $0.events() }.filter { $0.event == .prekeyPublished }.map(
      \.reason)
      == [prekey.prekeyID.uuidString.lowercased()])
  // The next reply names it: nothing more is sent.
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: prekey.prekeyID))
  #expect(!setup.transport.hasPendingPublication)
  #expect(await engine.prekeysHeld == 1)
}

/// A worker with no roster has nothing to sign a prekey under.
@Test(.timeLimit(.minutes(1))) func aWorkerWithoutARosterMakesNoPrekey() async throws {
  let setup = try setupWithoutPrekey()
  let engine = try setup.engine()
  try await engine.maintainPrekeys()
  #expect(await engine.prekeysHeld == 0)
  #expect(!setup.transport.hasPending)
}

@Test(.timeLimit(.minutes(1))) func aPrekeyIsPublishedAgainWhenTheCoordinatorHoldsAnotherOrNone() async throws
{
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let stored = try #require(await engine.currentPrekey)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let publication = try await setup.transport.nextPublication()
  // The same bytes as kept: the coordinator lost it, as after a restore.
  #expect(publication.request.object == stored.object)
  publication.answer(.prekeyHeld(stored.id))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
}

/// A retryable refusal sends the same bytes again under the back-off; a definitive one is logged, and the prekey is
/// not sent again under the same roster.
@Test(.timeLimit(.minutes(1))) func aRefusedPublicationIsRetriedOnlyWhenRetryable() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: .some(nil)))
  let first = try await setup.transport.nextPublication()
  first.answer(.refused(CoordinatorProblem(status: 409, reason: "roster_changed")))
  try await setup.advanceSleeper(by: .seconds(60))
  let again = try await setup.transport.nextPublication()
  #expect(again.request.object == first.request.object)
  again.answer(.refused(CoordinatorProblem(status: 403, reason: "signer_not_active")))
  try await eventually { setup.log.entries("prekey_publish_refused").count == 1 }
  #expect(setup.log.entries("prekey_publish_refused").first?.metadata["reason"] == "signer_not_active")
  try await setup.heartbeatRound(engine, reply: try setup.reply(prekeyID: .some(nil)))
  #expect(!setup.transport.hasPendingPublication)
}

@Test(.timeLimit(.minutes(1))) func aPrekeyIsReplacedEvery24Hours() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  setup.fleet.clock.advance(by: 86_399)
  let checkpoint = try setup.fleet.checkpoint(of: setup.fleet.roster)
  let fresh = DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: checkpoint)
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: fresh))
  #expect(await engine.currentPrekey?.id == setup.prekeyID)
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: fresh))
  let publication = try await setup.transport.nextPublication()
  let rotated = try verified(publication.request.object, by: setup.fleet)
  #expect(rotated.issuedAt == Fleet.start + 86_400)
  #expect(await engine.currentPrekey?.id == rotated.prekeyID)
  // The previous one is kept: jobs sealed to it may still come.
  #expect(await engine.prekeysHeld == 2)
  publication.answer(.prekeyHeld(rotated.prekeyID))
  try await eventually { setup.log.entries("prekey_published").count == 1 }
  // A reply naming the previous one, as from a coordinator put back from a snapshot, sends the current one again.
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: fresh, prekeyID: setup.prekeyID))
  let again = try await setup.transport.nextPublication()
  #expect(again.request.object == publication.request.object)
  again.answer(.prekeyHeld(rotated.prekeyID))
  #expect(await engine.prekeysHeld == 2)
}

/// A roster that raises the epoch makes every published prekey stale: a new one is made and published at once.
@Test(.timeLimit(.minutes(1))) func aRosterRaisingTheEpochMakesANewPrekey() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: try setup.chain()))
  let raised = try setup.fleet.successor(of: setup.fleet.roster) { $0.epoch = 2 }
  let delivered = DeliveredRosters(
    rosters: [raised.encoded], rosterVersion: 2, checkpoint: try setup.fleet.checkpoint(of: raised))
  try await setup.heartbeatRound(engine, reply: try setup.reply(rosters: delivered))
  let publication = try await setup.transport.nextPublication()
  let renewed = try verified(publication.request.object, by: setup.fleet, under: raised)
  #expect(try SignedObject(parsing: publication.request.object).header.epoch == 2)
  #expect(await engine.currentPrekey?.id == renewed.prekeyID)
  publication.answer(.prekeyHeld(renewed.prekeyID))
}

/// The coordinator holds a prekey of this node's that the worker does not, as when its state directory was put back
/// from a copy: the worker makes a newer one rather than publish one the coordinator would not take.
@Test(.timeLimit(.minutes(1))) func aPrekeyTheWorkerDoesNotHoldIsReplaced() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let unknown = try #require(UUID(uuidString: "00000000-0000-4000-8000-0000000000aa"))
  // A second on, so the new prekey is the newer whatever its id.
  setup.fleet.clock.advance(by: 1)
  try await setup.heartbeatRound(
    engine, reply: try setup.reply(rosters: try setup.chain(), prekeyID: unknown))
  let publication = try await setup.transport.nextPublication()
  let replacement = try verified(publication.request.object, by: setup.fleet)
  #expect(replacement.prekeyID != setup.prekeyID)
  publication.answer(.prekeyHeld(replacement.prekeyID))
}

// MARK: - Deletion

@Test(.timeLimit(.minutes(1))) func aPrekeyIsDeleted86640SecondsAfterItsExpiry() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  let path = setup.prekeyFiles.path(of: setup.prekeyID)
  setup.fleet.clock.advance(by: TimeInterval(PrekeyVerifier.maximumLifetime + 86_639))
  await engine.watch()
  #expect(FileManager.default.fileExists(atPath: path))
  #expect(await engine.prekeysHeld == 1)
  setup.fleet.clock.advance(by: 1)
  await engine.watch()
  #expect(!FileManager.default.fileExists(atPath: path))
  #expect(await engine.prekeysHeld == 0)
  #expect(setup.log.entries("prekey_deleted").count == 1)
  #expect(
    try setup.database.withConnection { try $0.events() }.filter { $0.event == .prekeyDeleted }.map(\.reason)
      == [setup.prekeyID.uuidString.lowercased()])
}

// MARK: - Alerts

/// No valid prekey held by the coordinator for 15 minutes raises `prekey_unpublished`, once per episode.
@Test(.timeLimit(.minutes(1))) func anUnpublishedPrekeyIsRaisedAfter15Minutes() async throws {
  let setup = try EngineSetup()
  let engine = try setup.engine()
  func raised() -> [WorkerAlert] {
    setup.alerts.all.filter { if case .prekeyUnpublished = $0 { true } else { false } }
  }
  setup.clock.advance(by: .seconds(899))
  await engine.watch()
  #expect(raised().isEmpty)
  setup.clock.advance(by: .seconds(1))
  await engine.watch()
  #expect(raised() == [.prekeyUnpublished(unpublishedSeconds: 900)])
  await engine.watch()
  #expect(raised().count == 1)
  // Published: the episode ends; losing it again starts another.
  await engine.coordinatorHolds(setup.prekeyID)
  await engine.watch()
  await engine.coordinatorHolds(nil)
  await engine.watch()
  setup.clock.advance(by: .seconds(900))
  await engine.watch()
  #expect(raised().count == 2)
}

// MARK: - Files

@Test(.timeLimit(.minutes(1))) func aRestartedWorkerHoldsItsPrekeysAgain() async throws {
  let setup = try EngineSetup()
  let first = try setup.engine()
  let held = try #require(await first.currentPrekey)
  let restarted = try setup.engine()
  let again = try #require(await restarted.currentPrekey)
  #expect(again.id == held.id)
  #expect(again.object == held.object)
  #expect(again.key.publicKeyRepresentation == held.key.publicKeyRepresentation)
}

/// A file named as a prekey that is not one this node wrote stops the worker from starting; one a crash left half
/// written is removed.
@Test(.timeLimit(.minutes(1))) func aDamagedPrekeyFileStopsTheWorker() throws {
  let setup = try EngineSetup()
  let path = setup.prekeyFiles.path(of: setup.prekeyID)
  var contents = try Data(contentsOf: URL(fileURLWithPath: path))
  contents[PrekeyFiles.tag.count] ^= 0x01
  try FileManager.default.removeItem(atPath: path)
  #expect(
    FileManager.default.createFile(atPath: path, contents: contents, attributes: [.posixPermissions: 0o600]))
  #expect(throws: WorkerStartupError.prekeys(.malformed(path: path))) { try setup.engine() }

  // Another node's prekey under this node's name is refused too.
  try FileManager.default.removeItem(atPath: path)
  let other = try setup.fleet.publishedPrekey(for: Fleet.otherMac, uniqueID: setup.prekeyID)
  #expect(
    FileManager.default.createFile(
      atPath: path,
      contents: PrekeyFiles.tag + (try Fleet.prekeyKey(for: Fleet.otherMac)).representation + other,
      attributes: [.posixPermissions: 0o600]))
  #expect(throws: WorkerStartupError.prekeys(.malformed(path: path))) { try setup.engine() }

  // This node's own prekey under another prekey's name is refused: it would never be deleted by its own name.
  try FileManager.default.removeItem(atPath: path)
  let renamed = setup.prekeyFiles.path(of: UUID())
  let own = try setup.fleet.publishedPrekey(for: Fleet.mac, uniqueID: setup.prekeyID)
  #expect(
    FileManager.default.createFile(
      atPath: renamed,
      contents: PrekeyFiles.tag + (try Fleet.prekeyKey(for: Fleet.mac)).representation + own,
      attributes: [.posixPermissions: 0o600]))
  #expect(throws: WorkerStartupError.prekeys(.malformed(path: renamed))) { try setup.engine() }
}

@Test(.timeLimit(.minutes(1))) func aPrekeyFileOpenToOthersStopsTheWorker() throws {
  let setup = try EngineSetup()
  let path = setup.prekeyFiles.path(of: setup.prekeyID)
  #expect(chmod(path, 0o644) == 0)
  #expect(throws: WorkerStartupError.prekeys(.storage(.insecurePermissions(path: path)))) {
    try setup.engine()
  }
}

@Test(.timeLimit(.minutes(1))) func aHalfWrittenPrekeyFileIsRemoved() throws {
  let setup = try EngineSetup()
  let leftover = "\(setup.prekeyFiles.directory)/.\(UUID().uuidString.lowercased()).\(UUID().uuidString).tmp"
  #expect(
    FileManager.default.createFile(
      atPath: leftover, contents: Data([1]), attributes: [.posixPermissions: 0o600]))
  _ = try setup.engine()
  #expect(!FileManager.default.fileExists(atPath: leftover))
}
