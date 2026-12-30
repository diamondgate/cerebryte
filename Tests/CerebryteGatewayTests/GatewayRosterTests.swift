import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionClient
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

// The roster the gateway judges by never falls behind the roster its database stores, whatever fails between them.

/// The checkpoint of a roster that ends the gateway's standing cannot be stored, after the roster was: the gateway
/// holds the roster as it was stored, so its standing ends and every session with it, logs `roster_store_unavailable`
/// and answers the storage error. Once the checkpoint can be stored, the same delivery stores it.
@Test(.timeLimit(.minutes(1))) func aCheckpointThatCannotBeStoredLeavesTheRosterStoredHeld() async throws {
  let scene = try GatewayScene()
  let worker = try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] }
  let delivery = DeliveredRosters(
    rosters: [worker.encoded], rosterVersion: worker.rosterVersion,
    checkpoint: try scene.fleet.checkpoint(of: worker))
  let gateway = try scene.gateway(on: try scene.enrolled())
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  #expect(try await phone.listing() == .success(["claude-opus", "local-small"]))
  try gateway.database.withConnection {
    try $0.execute(
      "CREATE TRIGGER checkpoint_unwritable BEFORE INSERT ON roster_checkpoint BEGIN SELECT RAISE(ABORT, 'x'); END"
    )
  }

  #expect(throws: ClientFailure.storeUnavailable) { try gateway.roster.receive(delivery) }
  #expect(gateway.roster.held.head.rosterVersion == worker.rosterVersion)
  #expect(gateway.roster.held.checkpoint == nil)
  #expect(
    scene.log.entries("roster_store_unavailable").map { $0.metadata["source"]?.description } == ["directory"])
  #expect(
    scene.log.entries("gateway_standing_changed").map { $0.metadata["standing"]?.description } == [
      "node_model_serve_not_held"
    ])
  #expect(scene.log.entries("gateway_not_serving").count == 1)
  #expect(gateway.metrics.series(MetricCatalog.sessionsActive)[[:]] == 0)
  #expect(
    gateway.metrics.series(MetricCatalog.authzRosterVersion)[["verifier": "gateway"]]
      == Double(worker.rosterVersion))

  try gateway.database.withConnection { try $0.execute("DROP TRIGGER checkpoint_unwritable") }
  #expect(try gateway.roster.receive(delivery))
  #expect(gateway.roster.held.checkpoint?.rosterVersion == worker.rosterVersion)
  // The roster was stored already, and is held already: nothing is caught up from the database.
  #expect(scene.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }.isEmpty)
  #expect(scene.log.entries("roster_store_unavailable").count == 1)
}

/// A gateway whose database stores a roster it does not hold, as an adoption interrupted after the roster was stored
/// would leave it, holds what the database stores, verified again, when a delivery repeats that roster: logged as
/// adopted from the store, its standing judged under it.
@Test(.timeLimit(.minutes(1))) func aRosterStoredButNotHeldIsHeldWhenItIsDeliveredAgain() async throws {
  let scene = try GatewayScene()
  let worker = try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] }
  let gateway = try scene.gateway(on: try scene.enrolled())
  let store = RosterStore(database: gateway.database, trust: scene.fleet.fleetTrust, clock: scene.clock)
  #expect(try store.adopt(worker.encoded, onto: gateway.roster.held).adopted)
  #expect(gateway.roster.held.head.rosterVersion == scene.roster.rosterVersion)

  #expect(
    try gateway.roster.receive(
      DeliveredRosters(
        rosters: [worker.encoded], rosterVersion: worker.rosterVersion,
        checkpoint: try scene.fleet.checkpoint(of: worker))))
  #expect(gateway.roster.held.head.contentHash == worker.contentHash)
  #expect(gateway.roster.held.checkpoint?.rosterVersion == worker.rosterVersion)
  #expect(
    scene.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }
      .map { $0.metadata["version"]?.description } == ["\(worker.rosterVersion)"])
  #expect(
    scene.log.entries("gateway_standing_changed").map { $0.metadata["standing"]?.description } == [
      "node_model_serve_not_held"
    ])
  // Once held, the same delivery changes nothing, and the store, no further ahead, isn't read again: a stored roster
  // that would now fail its load goes unnoticed until a restart reads it.
  try tamper(gateway.database, "UPDATE rosters SET issued_at = issued_at + 1 WHERE version = 1")
  #expect(
    !(try gateway.roster.receive(
      DeliveredRosters(rosters: [worker.encoded], rosterVersion: worker.rosterVersion, checkpoint: nil))))
  #expect(scene.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }.count == 1)
  #expect(scene.log.entries("roster_load_failed").isEmpty)
}

/// A repeat of the roster held, with nothing newer stored, reads only the newest stored version: the chain is not
/// loaded again, so one that would now fail its load is not noticed, and nothing is logged.
@Test(.timeLimit(.minutes(1))) func aRepeatOfTheRosterHeldDoesNotLoadTheChainAgain() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let head = gateway.roster.held.head
  try tamper(gateway.database, "UPDATE rosters SET issued_at = issued_at + 1 WHERE version = 1")
  for _ in 0..<2 {
    #expect(
      !(try gateway.roster.receive(
        DeliveredRosters(
          rosters: [scene.roster.encoded], rosterVersion: scene.roster.rosterVersion, checkpoint: nil)
      )))
  }
  #expect(gateway.roster.held.head.contentHash == head.contentHash)
  #expect(scene.log.entries("roster_load_failed").isEmpty)
  #expect(scene.log.entries("roster_store_unavailable").isEmpty)
  #expect(scene.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }.isEmpty)
}

/// A stored chain ahead of the roster held that fails its load is logged, and the roster held is kept.
@Test(.timeLimit(.minutes(1))) func aStoredChainThatFailsItsLoadIsLoggedAndTheRosterHeldIsKept() async throws
{
  let scene = try GatewayScene()
  let (gateway, worker) = try storedNotHeld(scene)
  // The successor is the newest roster stored.
  try tamper(
    gateway.database,
    "UPDATE rosters SET issued_at = issued_at + 1 WHERE version = (SELECT max(version) FROM rosters)")

  #expect(
    !(try gateway.roster.receive(
      DeliveredRosters(rosters: [worker.encoded], rosterVersion: worker.rosterVersion, checkpoint: nil))))
  #expect(gateway.roster.held.head.contentHash == scene.roster.contentHash)
  let failed = scene.log.entries("roster_load_failed")
  #expect(failed.count == 1)
  #expect(failed.first?.level == .error)
  #expect(failed.first?.metadata["version"]?.description == "\(worker.rosterVersion)")
  #expect(failed.first?.metadata["reason"]?.description == "stored_columns_disagree")
  #expect(failed.first?.metadata["source"]?.description == "store")
  #expect(scene.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }.isEmpty)
}

/// A store whose newest version cannot be read is logged, and the roster held is kept.
@Test(.timeLimit(.minutes(1))) func aStoreThatCannotBeReadOnARepeatIsLoggedAndTheRosterHeldIsKept()
  async throws
{
  let scene = try GatewayScene()
  let (gateway, worker) = try storedNotHeld(scene)
  // The rows are still found by content hash, so the repeat is still a repeat; only the version is unreadable.
  try gateway.database.withConnection {
    try $0.execute("ALTER TABLE rosters RENAME COLUMN version TO renamed")
  }

  #expect(
    !(try gateway.roster.receive(
      DeliveredRosters(rosters: [worker.encoded], rosterVersion: worker.rosterVersion, checkpoint: nil))))
  #expect(gateway.roster.held.head.contentHash == scene.roster.contentHash)
  let unavailable = scene.log.entries("roster_store_unavailable")
  #expect(unavailable.map { $0.metadata["source"]?.description } == ["store"])
  #expect(unavailable.first?.level == .warning)
  #expect(scene.log.entries("roster_load_failed").isEmpty)
  #expect(scene.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }.isEmpty)
}

/// A stored roster caught up whose stored checkpoint the load refuses is held without it, and the refusal is logged
/// as the load at start logs it.
@Test(.timeLimit(.minutes(1))) func aStoredCheckpointTheCatchUpRefusesIsLogged() async throws {
  let scene = try GatewayScene()
  let (gateway, worker) = try storedNotHeld(scene)
  let store = RosterStore(database: gateway.database, trust: scene.fleet.fleetTrust, clock: scene.clock)
  let stored = try #require(try store.load().held)
  _ = try store.adoptCheckpoint(try scene.fleet.checkpoint(of: worker), onto: stored)
  try tamper(gateway.database, "UPDATE roster_checkpoint SET object = X'00'")

  #expect(
    try gateway.roster.receive(
      DeliveredRosters(rosters: [worker.encoded], rosterVersion: worker.rosterVersion, checkpoint: nil)))
  #expect(gateway.roster.held.head.contentHash == worker.contentHash)
  #expect(gateway.roster.held.checkpoint == nil)
  let refused = scene.log.entries("roster_checkpoint_refused")
  #expect(refused.map { $0.metadata["source"]?.description } == ["store"])
  #expect(refused.first?.metadata["reason"] != nil)
  #expect(refused.first?.level == .warning)
}

/// A gateway at the scene's roster whose database also stores a successor it does not hold.
private func storedNotHeld(_ scene: GatewayScene) throws -> (ComposedGateway, VerifiedRoster) {
  let worker = try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] }
  let gateway = try scene.gateway(on: try scene.enrolled())
  let store = RosterStore(database: gateway.database, trust: scene.fleet.fleetTrust, clock: scene.clock)
  #expect(try store.adopt(worker.encoded, onto: gateway.roster.held).adopted)
  return (gateway, worker)
}

/// Changes a stored roster's row past the table's append-only trigger, as only damage to the file could.
private func tamper(_ database: Database, _ update: StaticString) throws {
  try database.withConnection { connection in
    try connection.execute("DROP TRIGGER IF EXISTS rosters_no_update")
    try connection.execute(update)
  }
}

/// A gateway whose database stores a checkpoint newer than the one it holds, as another writer would leave it, holds
/// that checkpoint when a delivery repeats it, and stays fresh.
@Test(.timeLimit(.minutes(1))) func aCheckpointStoredButNotHeldIsHeldWhenItIsDeliveredAgain() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled())
  let held = gateway.roster.held
  let issuedAt = (held.checkpoint?.issuedAt ?? 0) + 60
  let newer = try scene.fleet.checkpoint(of: held.head, issuedAt: issuedAt)
  let store = RosterStore(database: gateway.database, trust: scene.fleet.fleetTrust, clock: scene.clock)
  #expect(try store.adoptCheckpoint(newer, onto: held).checkpoint?.issuedAt == issuedAt)
  #expect(gateway.roster.held.checkpoint?.issuedAt != issuedAt)

  #expect(
    try gateway.roster.receive(
      DeliveredRosters(rosters: [], rosterVersion: held.head.rosterVersion, checkpoint: newer)))
  #expect(gateway.roster.held.checkpoint?.issuedAt == issuedAt)
}

/// The work the gateway's roster freshness is bounded for, as #336 decided: a start spends the provider credential, so
/// it is bounded as secret-bearing work, 900 s; the sessions, the listing, reads and cancels as any other work, 86 400 s.
@Test(.timeLimit(.minutes(1))) func aStartIsBoundedAsSecretBearingWorkAndTheRestAsOtherWork() {
  #expect(ModelRequests.startWork == .secretBearing)
  #expect(RosterStaleness(roster: nil, checkpoint: nil).bound(for: ModelRequests.startWork) == 900)
  #expect(GatewayRoster.boundingWork == .other)
  #expect(RosterStaleness(roster: nil, checkpoint: nil).bound(for: GatewayRoster.boundingWork) == 86_400)
}
