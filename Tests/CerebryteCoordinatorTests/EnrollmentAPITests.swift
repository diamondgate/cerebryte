import CerebryteEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator

// The enrollment operations over HTTP (docs/spec/enrollment.md, "Routing"): what each answers, with which status,
// and what the coordinator logs, which never holds a token or the bundle.

private let enrollmentRequestMediaType = "application/vnd.cerebryte.enrollment-request"

private struct AuthorityBody: Decodable {
  let identity_key: String
  let prekey: String
  let clock: Times?

  struct Times: Decodable {
    let received_at_milliseconds: Int64
    let replied_at_milliseconds: Int64
  }
}

private struct SlotBody: Decodable, Equatable {
  let token_id: String
  let expires_at: Int64
}

private struct ReceiptBody: Decodable, Equatable {
  let request_id: String
}

private struct PendingBody: Decodable {
  let requests: [String]
}

extension TestClientProtocol {
  fileprivate func get(_ uri: String) async throws -> TestResponse {
    try await execute(uri: uri, method: .get)
  }
}

/// A coordinator holding the fleet's genesis roster as published, and the fleet's enrollment authority.
private func enrollment(
  trust: Fleet.Trust = .development
) throws -> (coordinator: Coordinator, scene: EnrollmentScene) {
  let coordinator = try Coordinator(published: false, trust: trust)
  return (coordinator, try EnrollmentScene(fleet: coordinator.fleet))
}

/// The authority's answer says when the coordinator received the request and replied, by its raw clock, so a device
/// measures its clock before it sends anything (docs/spec/time.md, "Enrollment").
@Test(.timeLimit(.minutes(1))) func theAuthoritysAnswerSaysWhenTheCoordinatorReceivedItAndReplied()
  async throws
{
  let (coordinator, scene) = try enrollment()
  coordinator.fleet.clock.advance(by: 0.25)
  try await coordinator.application().test(.router) { client in
    #expect(try await client.put("/roster", coordinator.fleet.roster.encoded).status == .ok)
    #expect(try await client.put("/enrollment/authority", scene.prekeyObject).status == .ok)
    let times = try #require(try await client.get("/enrollment/authority").json(AuthorityBody.self).clock)
    #expect(times.received_at_milliseconds == Fleet.start * 1_000 + 250)
    #expect(times.replied_at_milliseconds >= times.received_at_milliseconds)
  }
}

@Test(.timeLimit(.minutes(1))) func aDeviceEnrollsThroughTheCoordinator() async throws {
  for trust in [Fleet.Trust.production, .development] {
    let (coordinator, scene) = try enrollment(trust: trust)
    let log = CapturedLog()
    let (bundle, announcement) = try scene.issue()
    let tokenID = bundle.token.id.uuidString.lowercased()
    try await coordinator.application(log: log).test(.router) { client in
      #expect(try await client.put("/roster", coordinator.fleet.roster.encoded).status == .ok)
      #expect(try await client.get("/enrollment/authority").problem?.reason == "not_found")
      #expect(try await client.put("/enrollment/authority", scene.prekeyObject).status == .ok)
      let served = try await client.get("/enrollment/authority").json(AuthorityBody.self)
      #expect(Data(base64Encoded: served.identity_key) == scene.authorityKey.rawRepresentation)
      #expect(Data(base64Encoded: served.prekey) == scene.prekeyObject)

      let slot = try await client.put("/enrollment/tokens/\(tokenID)", announcement)
      #expect(try slot.json(SlotBody.self) == SlotBody(token_id: tokenID, expires_at: Fleet.start + 600))

      let (pending, replyKey) = try scene.device(bundle)
      let requestID = pending.requestID.uuidString.lowercased()
      let sent = try await client.post(
        "/enrollment/requests", pending.envelope.encoded, mediaType: enrollmentRequestMediaType)
      #expect(sent.status == .created)
      #expect(try sent.json(ReceiptBody.self) == ReceiptBody(request_id: requestID))
      let resent = try await client.post(
        "/enrollment/requests", pending.envelope.encoded, mediaType: enrollmentRequestMediaType)
      #expect(resent.status == .ok)
      #expect(try await client.get("/enrollment/requests/\(requestID)/response").status == .noContent)

      let waiting = try await client.post(
        "/enrollment/requests/pending", try scene.authority.pendingRequest(current: coordinator.fleet.roster))
      #expect(
        try waiting.json(PendingBody.self).requests.compactMap { Data(base64Encoded: $0) } == [
          pending.envelope.encoded
        ])

      let approval = try scene.approve(pending)
      #expect(try await client.put("/roster", approval.roster.encoded).status == .ok)
      #expect(try await client.put("/roster/checkpoint", approval.checkpoint).status == .ok)
      let stored = try await client.put("/enrollment/requests/\(requestID)/response", approval.response)
      #expect(stored.status == .ok)
      let fetched = try await client.get("/enrollment/requests/\(requestID)/response")
      #expect(fetched.status == .ok)
      #expect(fetched.headers[.contentType] == signedObjectMediaType)
      let response = Data(buffer: fetched.body)
      #expect(response == approval.response)
      let opened = try pending.open(response, replyKey: replyKey, clock: coordinator.fleet.clock)
      #expect(opened.rosterVersion == approval.roster.rosterVersion)
    }
    let tokens = log.all.map(\.1)
    #expect(
      tokens.filter { $0.hasPrefix("enrollment_") } == [
        "enrollment_token_opened", "enrollment_request_received", "enrollment_response_stored",
      ])
    let opened = try #require(log.all.first { $0.1 == "enrollment_token_opened" })
    #expect(opened.2["token_id"] == "\(tokenID)")
    let received = try #require(log.all.first { $0.1 == "enrollment_request_received" })
    #expect(received.2["token_id"] == "\(tokenID)")
    // Nothing logged holds the bundle, which holds the token.
    let logged = log.all.map { "\($0.1) \($0.2)" }.joined()
    #expect(!logged.contains(bundle.line))
    #expect(!logged.contains(String(bundle.line.split(separator: ":")[4])))
  }
}

/// A request is refused with the status of each reason, and logged with it; one with no open token alerts too.
@Test(.timeLimit(.minutes(1))) func refusedEnrollmentRequestsAnswerTheirStatusAndAreLogged() async throws {
  let (coordinator, scene) = try enrollment()
  let log = CapturedLog()
  let (unannounced, _) = try scene.issue()
  let (orphan, _) = try scene.device(unannounced)
  let (bundle, announcement) = try scene.issue()
  let (first, _) = try scene.device(bundle)
  let (second, _) = try scene.device(bundle)
  try await coordinator.application(log: log).test(.router) { client in
    _ = try await client.put("/roster", coordinator.fleet.roster.encoded)
    _ = try await client.put("/enrollment/tokens/\(bundle.token.id.uuidString.lowercased())", announcement)
    func send(_ envelope: Data, mediaType: String = enrollmentRequestMediaType) async throws -> (Int, String?)
    {
      let response = try await client.post("/enrollment/requests", envelope, mediaType: mediaType)
      return (Int(response.status.code), response.problem?.reason)
    }
    #expect(try await send(orphan.envelope.encoded) == (403, "token_not_open"))
    #expect(try await send(orphan.envelope.encoded) == (403, "token_not_open"))
    #expect(try await send(first.envelope.encoded).0 == 201)
    #expect(try await send(second.envelope.encoded) == (409, "token_used"))
    #expect(try await send(Data("x".utf8)) == (400, "invalid_request"))
    #expect(try await send(Data(count: EnrollmentEnvelope.maximumCount + 1)) == (413, "body_too_large"))
    #expect(try await send(first.envelope.encoded, mediaType: signedObjectMediaType).0 == 415)
  }
  // Each reason is logged once per window, with the count not logged since.
  let refused = log.all.filter { $0.1 == "enrollment_request_refused" }
  #expect(
    refused.compactMap { $0.2["reason"]?.description } == [
      "token_not_open", "token_used", "invalid_request", "body_too_large",
    ])
  #expect(refused.allSatisfy { $0.2["suppressed"] == "0" })
  #expect(
    coordinator.queue.metrics.series(MetricCatalogue.enrollmentAttemptsTotal) == [
      ["result": "refused"]: 4, ["result": "received"]: 1,
    ])
  coordinator.fleet.clock.advance(by: TimeInterval(JobQueue.defaultEnrollmentLogWindow))
  try await coordinator.application(log: log).test(.router) { client in
    let response = try await client.post(
      "/enrollment/requests", orphan.envelope.encoded, mediaType: enrollmentRequestMediaType)
    #expect(response.problem?.reason == "token_not_open")
  }
  let later = try #require(log.all.last { $0.1 == "enrollment_request_refused" })
  #expect(later.2["reason"] == "token_not_open")
  #expect(later.2["suppressed"] == "1")
}

@Test(.timeLimit(.minutes(1))) func anEnrollmentWithoutTokenIsLoggedAsAnAlert() {
  let captured = CapturedLog()
  let logger = Logger(label: "test") { _ in captured }
  alertSink(logger).queueAlerts(
    .enrollmentWithoutToken(tokenID: "00000000-0000-0000-0000-000000000001", suppressed: 3))
  let entry = captured.all.first
  #expect(entry?.0 == .warning)
  #expect(entry?.1 == "enrollment_without_token")
  #expect(entry?.2["token_id"] == "00000000-0000-0000-0000-000000000001")
  #expect(entry?.2["suppressed"] == "3")
  #expect(entry?.2["alert"] == "true")
}

/// The authority's operations answer the status of each refusal; ids in a path are lowercase UUIDs.
@Test(.timeLimit(.minutes(1))) func authorityOperationsAnswerTheirStatus() async throws {
  let (coordinator, scene) = try enrollment()
  let fleet = coordinator.fleet
  let (bundle, announcement) = try scene.issue()
  let tokenID = bundle.token.id.uuidString.lowercased()
  let byNode = try fleet.sign(
    .enrollmentToken, body: JSONEncoder().encode(EnrollmentTokenBody(tokenID: bundle.token.id)),
    by: Fleet.mac,
    audience: "coordinator")
  try await coordinator.application().test(.router) { client in
    #expect(
      try await client.put("/enrollment/tokens/\(tokenID)", announcement).problem?.reason
        == "roster_unavailable")
    _ = try await client.put("/roster", fleet.roster.encoded)
    let notAuthority = try await client.put("/enrollment/tokens/\(tokenID)", byNode)
    #expect(notAuthority.status == .forbidden)
    #expect(notAuthority.problem?.reason == "signers_not_authorized")
    let mismatch = try await client.put(
      "/enrollment/tokens/\(EnrollmentToken().id.uuidString.lowercased())", announcement)
    #expect(mismatch.status == .badRequest)
    #expect(mismatch.problem?.reason == "path_body_mismatch")
    let uppercase = try await client.put("/enrollment/tokens/\(tokenID.uppercased())", announcement)
    #expect(uppercase.problem?.reason == "path_body_mismatch")
    #expect(try await client.put("/enrollment/tokens/\(tokenID)", announcement).status == .ok)
    let unknown = try await client.get(
      "/enrollment/requests/\(SignedObjectHeader.newUniqueID().uuidString.lowercased())/response")
    #expect(unknown.status == .notFound)
    let pending = try scene.authority.pendingRequest(current: fleet.roster)
    #expect(try await client.post("/enrollment/requests/pending", pending).status == .ok)
    let replayed = try await client.post("/enrollment/requests/pending", pending)
    #expect(replayed.status == .conflict)
    #expect(replayed.problem?.reason == "replayed")
  }
}
