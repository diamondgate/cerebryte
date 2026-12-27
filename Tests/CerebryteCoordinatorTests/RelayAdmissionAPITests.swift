import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator

/// The RelayAdmissionState schema.
private struct RelayAdmissionStateBody: Decodable, Equatable {
  let relay_id: String
  let roster_version: Int64
  let issued_at: Int64
  let expires_at: Int64
  let content_hash: String
  let identities: Int64
  let development: Bool
}

/// A coordinator holding, at version 2, a roster naming a relay with the laptop marked `client` and `route`, if given,
/// marking the identity the coordinator pinned: its own.
private func relayCoordinator(routing coordinatorID: String? = nil, pinning pinned: String? = Fleet.otherMac)
  async throws -> (Coordinator, VerifiedRoster)
{
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  var marks: [String: [RelayUse]] = [Fleet.laptop: [.client]]
  if let coordinatorID { marks[coordinatorID] = [.route] }
  let relay = try fleet.relayRoster(after: fleet.roster, marks: marks)
  for roster in [fleet.roster, relay] { _ = try await coordinator.queue.publishRoster(roster.encoded) }
  if let pinned {
    guard
      case .pinned = try await coordinator.queue.pinCoordinatorIdentity(
        nodeID: pinned, publicKey: fleet.key(pinned).publicKey, requestID: UUID())
    else { throw CoordinatorTestError.unexpected }
  }
  return (coordinator, relay)
}

/// A record kept is answered with what is held and logged with its figures, never its keys; the same record again is
/// answered the same, and logged no more. A record that does not list the coordinator's own identity to route is kept,
/// with a warning.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aRelayAdmissionIsKeptOverTheAPIAndLogged(listingTheCoordinator: Bool) async throws {
  let (coordinator, relay) = try await relayCoordinator(routing: listingTheCoordinator ? Fleet.otherMac : nil)
  let fleet = coordinator.fleet
  let log = CapturedLog()
  let record = try fleet.relayAdmission(of: relay)
  let contentHash = try SignedObject(parsing: record).contentHash.lowercaseHex
  let expected = RelayAdmissionStateBody(
    relay_id: Fleet.relayID, roster_version: 2, issued_at: Fleet.start, expires_at: Fleet.start + 3600,
    content_hash: contentHash, identities: listingTheCoordinator ? 2 : 1, development: true)
  try await coordinator.application(log: log).test(.router) { client in
    for _ in 0..<2 {
      let response = try await client.put("/relay/admission", record)
      #expect(response.status == .ok)
      #expect(try response.json(RelayAdmissionStateBody.self) == expected)
    }
  }
  let kept = log.lines("relay_admission_kept")
  #expect(kept.count == 1)
  #expect(
    kept.first?.mapValues(\.description) == [
      "version": "2", "issued_at": "\(Fleet.start)", "expires_at": "\(Fleet.start + 3600)",
      "identities": "\(expected.identities)", "content_hash": contentHash, "development": "true",
    ])
  let omitted = log.lines("relay_admission_omits_coordinator")
  let omission: [[String: String]] =
    listingTheCoordinator ? [] : [["version": "2", "node_id": Fleet.otherMac]]
  #expect(omitted.map { $0.mapValues(\.description) } == omission)
  #expect(log.all.filter { $0.1 == "relay_admission_omits_coordinator" }.allSatisfy { $0.0 == .warning })
  #expect(await coordinator.queue.heldRelayAdmission() == record)
}

/// With no identity pinned, the coordinator has none of its own to look for: no warning.
@Test(.timeLimit(.minutes(1))) func aCoordinatorWithNoIdentityWarnsOfNoOmission() async throws {
  let (coordinator, relay) = try await relayCoordinator(pinning: nil)
  let log = CapturedLog()
  try await coordinator.application(log: log).test(.router) { client in
    let record = try coordinator.fleet.relayAdmission(of: relay)
    #expect(try await client.put("/relay/admission", record).status == .ok)
  }
  #expect(log.lines("relay_admission_kept").count == 1)
  #expect(log.lines("relay_admission_omits_coordinator").isEmpty)
}

/// Each refusal is answered with its status, as docs/spec/relay.md gives them, and counted where the API answers it.
@Test(.timeLimit(.minutes(1))) func refusedRelayAdmissionsAnswerTheirStatus() async throws {
  let (coordinator, relay) = try await relayCoordinator()
  let fleet = coordinator.fleet
  let held = try fleet.relayAdmission(of: relay)
  let next = try fleet.successor(of: relay) { $0.minimumEngineVersion = "0.0.3" }
  let empty = try fleet.encode(RelayAdmission.Body(identities: []))
  let log = CapturedLog()
  try await coordinator.application(log: log).test(.router) { client in
    #expect(try await client.put("/relay/admission", held).status == .ok)
    let cases: [(Data, HTTPResponse.Status, String)] = [
      (try fleet.relayAdmission(of: relay, issuedAt: Fleet.start - 1), .conflict, "stale_admission"),
      (try fleet.relayAdmission(of: relay, lifetime: 600), .conflict, "admission_conflict"),
      (
        try fleet.relayAdmission(of: relay, issuedAt: Fleet.start + 1, body: empty), .conflict,
        "admission_mismatch"
      ),
      (try fleet.relayAdmission(of: next), .serviceUnavailable, "roster_stale"),
      (Data("junk".utf8), .badRequest, "malformed"),
      (try Fleet(keys: .fresh).relayAdmission(of: relay), .unauthorized, "invalid_signature"),
      (
        try fleet.sign(
          .relayAdmission, body: empty, by: Fleet.mac, lifetime: 600,
          audience: RelayAdmission.audience(relayID: Fleet.relayID), rosterVersion: 2),
        .forbidden, "signers_not_authorized"
      ),
    ]
    for (body, status, reason) in cases {
      let response = try await client.put("/relay/admission", body)
      #expect(response.status == status, "\(reason)")
      #expect(response.problem?.reason == reason)
    }
    // The second of a reason within the minute is not logged; every one is counted.
    _ = try await client.put("/relay/admission", Data("junk".utf8))
  }
  #expect(await coordinator.queue.heldRelayAdmission() == held)
  let refused = log.lines("relay_admission_publication_refused")
  #expect(refused.count == 7)
  #expect(refused.allSatisfy { $0["suppressed"]?.description == "0" })
  #expect(
    coordinator.queue.metrics.value(
      MetricCatalog.queueRejectionsTotal, ["operation": "publishRelayAdmission", "reason": "malformed"]) == 2)
}

/// A request over the body limit, 1 MiB and 64 KiB, is refused 413 before anything of it is checked; one at the
/// limit is read and checked.
@Test(.timeLimit(.minutes(1))) func aRelayAdmissionOverTheRequestLimitIsTooLarge() async throws {
  let (coordinator, _) = try await relayCoordinator()
  let limit = RelayAdmission.maximumBodySize + (64 << 10)
  try await coordinator.application().test(.router) { client in
    let over = try await client.put("/relay/admission", Data(count: limit + 1))
    #expect(over.status == .contentTooLarge)
    #expect(over.problem?.reason == "body_too_large")
    let at = try await client.put("/relay/admission", Data(count: limit))
    #expect(at.status == .badRequest)
    #expect(at.problem?.reason == "malformed")
  }
}

/// A signed record whose body is a byte over 1 MiB, inside the request limit, is read and checked: 400
/// `body_too_large`, the record's own limit, not 413, the request's.
@Test(.timeLimit(.minutes(1))) func aBodyOverItsLimitInsideTheRequestLimitIsChecked() async throws {
  let (coordinator, relay) = try await relayCoordinator()
  let empty = Data(#"{"identities":[]}"#.utf8)
  let padding = RelayAdmission.maximumBodySize + 1 - empty.count
  let body = empty + Data(repeating: UInt8(ascii: " "), count: padding)
  let record = try coordinator.fleet.relayAdmission(of: relay, body: body)
  #expect(body.count == RelayAdmission.maximumBodySize + 1)
  #expect(record.count <= RelayAdmission.maximumBodySize + (64 << 10))
  try await coordinator.application().test(.router) { client in
    let response = try await client.put("/relay/admission", record)
    #expect(response.status == .badRequest)
    #expect(response.problem?.reason == "body_too_large")
  }
  #expect(await coordinator.queue.heldRelayAdmission() == nil)
}

/// A roster with no relay record takes no record: 409 `no_relay`. Before any roster, 503 `roster_unavailable`.
@Test(.timeLimit(.minutes(1))) func aRelayAdmissionWithoutARelayIsRefused() async throws {
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  try await coordinator.application().test(.router) { client in
    let early = try await client.put("/relay/admission", try fleet.relayAdmission(of: fleet.roster))
    #expect(early.status == .serviceUnavailable)
    #expect(early.problem?.reason == "roster_unavailable")
    #expect(try await client.put("/roster", fleet.roster.encoded).status == .ok)
    let none = try await client.put("/relay/admission", try fleet.relayAdmission(of: fleet.roster))
    #expect(none.status == .conflict)
    #expect(none.problem?.reason == "no_relay")
  }
}
