import CerebryteJobs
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodePublishesItsPrekeyAndItsHeartbeatRepliesNameIt() async throws {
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func refusedPrekeysAnswerTheirStatusAndAreLogged() async throws {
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func droppedPrekeysAndNodesWithoutOneAreLogged() throws {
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

private struct DirectoryBody: Decodable {
  let rosters: [String]
  let roster_version: Int64
  let roster_checkpoint: String?
  let prekeys: [String]
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDirectoryIsReadOverTheAPI() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  let log = CapturedLog()
  let prekey = try fleet.publishedPrekey()
  try await coordinator.application(log: log).test(.router) { client in
    #expect(try await client.put("/roster", fleet.roster.encoded).status == .ok)
    let checkpoint = try fleet.checkpoint(of: fleet.roster)
    #expect(try await client.put("/roster/checkpoint", checkpoint).status == .ok)
    #expect(try await client.put("/prekeys", prekey).status == .ok)
    let answered = try await client.post("/directory", try fleet.directoryRequest(rosterVersion: 0))
    #expect(answered.status == .ok)
    let body = try answered.json(DirectoryBody.self)
    #expect(body.rosters == [fleet.roster.encoded.base64EncodedString()])
    #expect(body.roster_version == 1)
    #expect(body.roster_checkpoint == checkpoint.base64EncodedString())
    #expect(body.prekeys == [prekey.base64EncodedString()])

    // A replayed request is refused after its signatures verified: it carries the rosters, like a heartbeat.
    let request = try fleet.directoryRequest(rosterVersion: 0)
    #expect(try await client.post("/directory", request).status == .ok)
    let replayed = try await client.post("/directory", request)
    #expect(replayed.status == .conflict)
    let problem = try replayed.json(ProblemWithRosters.self)
    #expect(problem.reason == "replayed")
    #expect(problem.rosters == [fleet.roster.encoded.base64EncodedString()])
    // A forged one is told nothing.
    let forged = try await client.post(
      "/directory",
      try fleet.sign(
        .directoryRequest, body: Data("{}".utf8), by: Fleet.laptop,
        signingKey: SoftwareCompositeSigningKey()))
    #expect(forged.status == .unauthorized)
    #expect(try forged.json(ProblemWithRosters.self).rosters == nil)
  }
  #expect(
    log.all.filter { $0.1 == "directory_request_refused" }.map { "\($0.2["reason"] ?? "")" } == [
      "replayed", "invalid_signature",
    ])
}

private struct ProblemWithRosters: Decodable {
  let reason: String
  let rosters: [String]?
}

/// A payload that is not a sealed box, or whose box header does not parse, is refused at submit with 400 and logged;
/// a sealed one is queued.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anUnsealedPayloadIsRefusedAtSubmit() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let log = CapturedLog()
  let uniqueID = SignedObjectHeader.newUniqueID()
  let box = try fleet.sealed(Data("echo hello".utf8), to: [Fleet.mac], by: Fleet.laptop, uniqueID: uniqueID)
  let malformed = try fleet.sign(
    .jobSpec, body: try fleet.encode(JobSpecBody(schedule: Fleet.defaultSchedule, payload: box + Data([0]))),
    by: Fleet.laptop, lifetime: 3600)
  try await coordinator.application(log: log).test(.router) { client in
    let cleartext = try await client.post("/jobs", try fleet.cleartextJobSpec())
    #expect(cleartext.status == .badRequest)
    #expect(cleartext.problem?.reason == "payload_not_sealed")
    let invalid = try await client.post("/jobs", malformed)
    #expect(invalid.status == .badRequest)
    #expect(invalid.problem?.reason == "invalid_sealed_payload")
    #expect(try await client.post("/jobs", try fleet.jobSpec()).status == .created)
  }
  #expect(
    log.all.filter { $0.1 == "submission_refused" }.map { "\($0.2["reason"] ?? "")" } == [
      "payload_not_sealed", "invalid_sealed_payload",
    ])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFailedSealingCheckIsLogged() throws {
  let log = CapturedLog()
  CoordinatorServer.alertLogger(Logger(label: "test") { _ in log })(
    .sealingCheckFailed(check: .nodesWithoutPrekey, reason: "store_unavailable"))
  #expect(log.all.map(\.1) == ["sealing_check_failed"])
  #expect(log.all[0].0 == .warning)
  #expect(log.all[0].2["check"] == "nodes_without_prekey")
  #expect(log.all[0].2["reason"] == "store_unavailable")
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aJobWithoutRecipientIsLogged() throws {
  let log = CapturedLog()
  CoordinatorServer.alertLogger(Logger(label: "test") { _ in log })(.jobWithoutRecipient(jobID: "ab"))
  #expect(log.all.map(\.1) == ["job_without_recipient"])
  #expect(log.all[0].0 == .warning)
  #expect(log.all[0].2["job_id"] == "ab")
}
