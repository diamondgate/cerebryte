import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator

private struct PrekeyStateBody: Decodable, Equatable {
  let node_id: String
  let prekey_id: String
  let expires_at: Int64
}

private struct HeartbeatPrekeyBody: Decodable {
  let prekey_id: String?
}

@Test(.timeLimit(.minutes(1))) func aNodePublishesItsPrekeyAndItsHeartbeatRepliesNameIt() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let log = CapturedLog()
  let prekey = try fleet.publishedPrekey()
  let id = try SignedObject(parsing: prekey).header.uniqueID.uuidString.lowercased()
  try await coordinator.application(log: log).test(.router) { client in
    let before = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(try before.json(HeartbeatPrekeyBody.self).prekey_id == nil)
    let published = try await client.put("/prekeys", prekey)
    #expect(published.status == .ok)
    #expect(
      try published.json(PrekeyStateBody.self)
        == PrekeyStateBody(
          node_id: Fleet.mac, prekey_id: id, expires_at: Fleet.start + PrekeyVerifier.maximumLifetime))
    let after = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(try after.json(HeartbeatPrekeyBody.self).prekey_id == id)
  }
  let entry = try #require(log.all.first { $0.1 == "prekey_published" })
  #expect(entry.0 == .info)
  #expect(entry.2["node_id"] == "\(Fleet.mac)")
  #expect(entry.2["prekey_id"] == "\(id)")
  #expect(entry.2["held_prekey_id"] == "\(id)")
}

@Test(.timeLimit(.minutes(1))) func refusedPrekeysAnswerTheirStatusAndAreLogged() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let log = CapturedLog()
  let notAKey = try fleet.sign(
    .prekey, body: try fleet.encode(PrekeyBody(publicKey: Data(count: 32))), by: Fleet.mac,
    audience: RosterVerifier.audience)
  try await coordinator.application(log: log).test(.router) { client in
    let laptop = try await client.put(
      "/prekeys", try fleet.prekey(for: Fleet.laptop, key: try Fleet.prekeyKey(for: Fleet.mac)))
    #expect(laptop.status == .forbidden)
    #expect(laptop.problem?.reason == "wrong_identity_kind")
    let invalid = try await client.put("/prekeys", notAKey)
    #expect(invalid.status == .badRequest)
    #expect(invalid.problem?.reason == "invalid_public_key")
    let tooLarge = try await client.put("/prekeys", Data(count: (64 << 10) + 1))
    #expect(tooLarge.status == .contentTooLarge)
    #expect(tooLarge.problem?.reason == "body_too_large")
    // At the limit the body is read and checked.
    #expect(try await client.put("/prekeys", Data(count: 64 << 10)).problem?.reason == "malformed")
  }
  #expect(
    log.all.filter { $0.1 == "prekey_publication_refused" }.map { "\($0.2["reason"] ?? "")" } == [
      "wrong_identity_kind", "invalid_public_key", "body_too_large", "malformed",
    ])
  #expect(!log.all.contains { $0.1 == "prekey_published" })
}

@Test(.timeLimit(.minutes(1))) func droppedPrekeysAndNodesWithoutOneAreLogged() throws {
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  CoordinatorServer.noticeLogger(logger)(
    .prekeyDropped(
      node: Fleet.mac, prekeyID: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)),
      reason: .epochRaised))
  CoordinatorServer.alertLogger(logger)(.nodeWithoutPrekey(node: Fleet.mac, missingSeconds: 30))
  #expect(log.all.map(\.1) == ["prekey_dropped", "node_without_prekey"])
  #expect(log.all[0].0 == .info)
  #expect(log.all[0].2["reason"] == "epoch_raised")
  #expect(log.all[0].2["prekey_id"] == "00000000-0000-0000-0000-000000000001")
  #expect(log.all[1].0 == .warning)
  #expect(log.all[1].2["node_id"] == "\(Fleet.mac)")
  #expect(log.all[1].2["missing_seconds"] == "30")
}
