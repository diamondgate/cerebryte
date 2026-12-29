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

/// The work the gateway's roster freshness is bounded for. The model-request operation must decide what it is for
/// a model call, which is tracked in #336; until then the listing is bounded as any other work.
@Test(.timeLimit(.minutes(1))) func theRostersBoundIsForOtherWork() {
  #expect(GatewayRoster.boundingWork == .other)
}
