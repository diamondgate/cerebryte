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
@testable import CerebryteSessionServer

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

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

/// Each operation the authority signs takes one of the verifications nothing has authenticated yet for the check of
/// its signatures: while none is free, each is refused 503 `verification_busy`, unchecked, so nothing of it is
/// recorded, and once one is free the same bytes are taken. Each refusal is counted by operation. A device's request,
/// which is checked by no signature, takes none.
@Test(.timeLimit(.minutes(1))) func eachSignedEnrollmentOperationTakesAVerification() async throws {
  let (coordinator, scene) = try enrollment()
  var settings = RateLimitSettings()
  settings.verificationsMaximum = 1
  let limits = coordinator.limits(settings)
  let (bundle, announcement) = try scene.issue()
  let (pending, _) = try scene.device(bundle)
  let requestID = pending.requestID.uuidString.lowercased()
  let approval = try scene.approve(pending)
  let ask = try scene.authority.pendingRequest(current: coordinator.fleet.roster)
  try await coordinator.application(rateLimitSettings: settings, limits: limits).test(.router) { client in
    #expect(try await client.put("/roster", coordinator.fleet.roster.encoded).status == .ok)
    func refusedBusy(_ answer: TestResponse, _ path: String) {
      #expect(answer.status == .serviceUnavailable, "\(path)")
      #expect(answer.problem?.reason == "verification_busy", "\(path)")
      #expect(answer.headers[.retryAfter] == "1", "\(path)")
    }
    let opening = [
      ("/enrollment/authority", scene.prekeyObject),
      ("/enrollment/tokens/\(bundle.token.id.uuidString.lowercased())", announcement),
    ]
    #expect(limits.verifications.take(.openSession))
    for (path, object) in opening { refusedBusy(try await client.put(path, object), path) }
    limits.verifications.give()
    for (path, object) in opening { #expect(try await client.put(path, object).status == .ok, "\(path)") }

    #expect(limits.verifications.take(.openSession))
    let sent = try await client.post(
      "/enrollment/requests", pending.envelope.encoded, mediaType: enrollmentRequestMediaType)
    #expect(sent.status == .created)
    refusedBusy(try await client.post("/enrollment/requests/pending", ask), "/enrollment/requests/pending")
    limits.verifications.give()
    #expect(try await client.post("/enrollment/requests/pending", ask).status == .ok)

    #expect(try await client.put("/roster", approval.roster.encoded).status == .ok)
    #expect(try await client.put("/roster/checkpoint", approval.checkpoint).status == .ok)
    let response = "/enrollment/requests/\(requestID)/response"
    #expect(limits.verifications.take(.openSession))
    refusedBusy(try await client.put(response, approval.response), response)
    limits.verifications.give()
    #expect(try await client.put(response, approval.response).status == .ok)
    #expect(Data(buffer: try await client.get(response).body) == approval.response)
  }
  let metrics = coordinator.queue.metrics
  for operation in [
    "publishEnrollmentPrekey", "openEnrollmentToken", "listPendingEnrollmentRequests",
    "storeEnrollmentResponse",
  ] {
    #expect(metrics.value(MetricCatalog.verificationBusyTotal, ["operation": operation]) == 1, "\(operation)")
  }
  #expect(metrics.series(MetricCatalog.verificationBusyTotal).count == 4)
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
    coordinator.queue.metrics.series(MetricCatalog.enrollmentAttemptsTotal) == [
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

// What a caller with no key costs the coordinator over HTTP (docs/spec/enrollment.md, "What a caller with no key
// costs").

/// However often a caller with no key reads the authority, reads a response or sends a request, the coordinator logs
/// no more than it did the first time: each refusal reason once per window, while every request is counted. (The
/// alert for a request under no open slot is raised once per window too, as the queue's tests show.)
@Test(.timeLimit(.minutes(1))) func repeatedEnrollmentCallsLogNothingMore() async throws {
  let (coordinator, scene) = try enrollment()
  let log = CapturedLog()
  let (bundle, announcement) = try scene.issue()
  let (pending, _) = try scene.device(bundle)
  let envelope = pending.envelope.encoded
  let requestID = pending.requestID.uuidString.lowercased()
  try await coordinator.application(log: log).test(.router) { client in
    _ = try await client.put("/roster", coordinator.fleet.roster.encoded)
    _ = try await client.put("/enrollment/authority", scene.prekeyObject)
    _ = try await client.put("/enrollment/tokens/\(bundle.token.id.uuidString.lowercased())", announcement)
    let sent = try await client.post("/enrollment/requests", envelope, mediaType: enrollmentRequestMediaType)
    #expect(sent.status == .created)
    func send(_ body: Data) async throws -> (Int, String?) {
      let response = try await client.post(
        "/enrollment/requests", body, mediaType: enrollmentRequestMediaType)
      return (Int(response.status.code), response.problem?.reason)
    }
    func round() async throws {
      #expect(try await client.get("/enrollment/authority").status == .ok)
      #expect(try await client.get("/enrollment/requests/\(requestID)/response").status == .noContent)
      let unknown = SignedObjectHeader.newUniqueID().uuidString.lowercased()
      #expect(try await client.get("/enrollment/requests/\(unknown)/response").status == .notFound)
      let underNoSlot = enrollmentEnvelope(envelope, naming: UUID(), request: UUID())
      #expect(try await send(underNoSlot) == (403, "token_not_open"))
      #expect(try await send(enrollmentEnvelope(envelope, request: UUID())) == (409, "token_used"))
      #expect(try await send(Data("x".utf8)) == (400, "invalid_request"))
      #expect(try await send(envelope).0 == 200)
    }
    try await round()
    let logged = log.all.count
    for _ in 0..<30 { try await round() }
    #expect(log.all.count == logged)
  }
  #expect(
    log.all.filter { $0.1 == "enrollment_request_refused" }.compactMap { $0.2["reason"]?.description } == [
      "token_not_open", "token_used", "invalid_request",
    ])
  #expect(
    coordinator.queue.metrics.series(MetricCatalog.enrollmentAttemptsTotal) == [
      ["result": "received"]: 1, ["result": "repeated"]: 31, ["result": "refused"]: 93,
    ])
}

/// The most a caller holding a request id draws from the coordinator is the response the authority stored, exact
/// bytes, and the authority can store none larger than `EnrollmentResponse.maximumCount`: a larger body is refused
/// as it is read, before any check.
@Test(.timeLimit(.minutes(1))) func aResponseReadDrawsNoMoreThanTheLargestResponseStored() async throws {
  let (coordinator, scene) = try enrollment()
  let (bundle, announcement) = try scene.issue()
  let (pending, _) = try scene.device(bundle)
  let path = "/enrollment/requests/\(pending.requestID.uuidString.lowercased())/response"
  try await coordinator.application().test(.router) { client in
    _ = try await client.put("/roster", coordinator.fleet.roster.encoded)
    _ = try await client.put("/enrollment/tokens/\(bundle.token.id.uuidString.lowercased())", announcement)
    _ = try await client.post(
      "/enrollment/requests", pending.envelope.encoded, mediaType: enrollmentRequestMediaType)
    let tooLarge = try await client.put(path, Data(count: EnrollmentResponse.maximumCount + 1))
    #expect(tooLarge.status.code == 413)
    #expect(tooLarge.problem?.reason == "body_too_large")
    #expect(try await client.get(path).status == .noContent)

    let approval = try scene.approve(pending)
    _ = try await client.put("/roster", approval.roster.encoded)
    _ = try await client.put("/roster/checkpoint", approval.checkpoint)
    #expect(try await client.put(path, approval.response).status == .ok)
    for _ in 0..<3 {
      let fetched = try await client.get(path)
      #expect(Data(buffer: fetched.body) == approval.response)
    }
  }
}

/// Nothing answers a UDP datagram sent to the listener's port, even one holding a whole request. Any receive error
/// counts as no answer, the port unreachable that loopback reports included, so this shows only that the listener
/// serves no UDP there.
@Test(.timeLimit(.minutes(1))) func theListenerAnswersNoDatagram() async throws {
  let (coordinator, _) = try enrollment()
  try await coordinator.application(.init(host: "127.0.0.1", port: 0)).test(.live) {
    (client: any TestClientProtocol) async throws in
    #expect(try await client.get("/enrollment/authority").problem?.reason == "roster_unavailable")
    let read = "GET /enrollment/authority HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
    #expect(datagramAnswer(to: client.port, Data(read.utf8)) == .none)
  }
}

private enum DatagramOutcome: Equatable {
  case none
  case answered(Int)
  case notSent(Int32)
}

/// Sends `payload` in one UDP datagram to `port` on 127.0.0.1 and waits up to two seconds for any datagram back.
private func datagramAnswer(to port: Int?, _ payload: Data) -> DatagramOutcome {
  guard let port, let portNumber = UInt16(exactly: port) else { return .notSent(EINVAL) }
  #if canImport(Glibc)
    let descriptor = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
  #else
    let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
  #endif
  guard descriptor >= 0 else { return .notSent(errno) }
  defer { close(descriptor) }
  var timeout = timeval(tv_sec: 2, tv_usec: 0)
  _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  var address = sockaddr_in()
  #if canImport(Darwin)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  #endif
  address.sin_family = sa_family_t(AF_INET)
  address.sin_port = portNumber.bigEndian
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  guard connected == 0 else { return .notSent(errno) }
  let sent = payload.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
  guard sent == payload.count else { return .notSent(errno) }
  var buffer = [UInt8](repeating: 0, count: 65_536)
  let received = recv(descriptor, &buffer, buffer.count, 0)
  return received >= 0 ? .answered(received) : .none
}
