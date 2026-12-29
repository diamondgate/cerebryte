import CerebryteMetrics
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

// Each identity's request budget over the API (docs/operations.md, "Rate limits"): every request inside a session,
// and a directory read outside one, charged to the identity that authenticated it.

private func served(
  _ scene: ServedScene, requestsPerMinute: Int64, log: CapturedLog? = nil
) throws -> some ApplicationProtocol {
  var settings = RateLimitSettings()
  settings.requestsPerMinute = requestsPerMinute
  let key = scene.fleet.key(SessionScene.coordinatorID)
  return try scene.coordinator.application(log: log, rateLimitSettings: settings, responderKey: { _ in key })
}

private struct ProblemReason: Decodable {
  let reason: String
}

private func reason(of response: SessionResponse?) -> String? {
  response.flatMap { try? JSONDecoder().decode(ProblemReason.self, from: $0.body).reason }
}

/// A request over its peer's budget is answered `rate_limited` inside the session, sealed as any answer, and the
/// session stays open: once the budget refills, the next request in it is answered. A signed directory read inside a
/// session is charged once, as the session's request.
@Test(.timeLimit(.minutes(1))) func aRequestOverBudgetInASessionIsRefusedAndTheSessionStaysOpen() async throws
{
  let scene = try await ServedScene()
  let log = CapturedLog()
  try await served(scene, requestsPerMinute: 60, log: log).test(.router) { client in
    let session = try await client.openSession(try scene.initiator())
    for index in 0..<60 {
      let request =
        index.isMultiple(of: 2)
        ? SessionRequest(method: "GET", path: "/jobs")
        : SessionRequest(
          method: "POST", path: "/directory", contentType: signedObjectMediaType,
          body: try scene.fleet.directoryRequest(rosterVersion: 2))
      #expect(try await client.send(request, in: session)?.status == 200, "request \(index)")
    }
    let refused = try await client.send(SessionRequest(method: "GET", path: "/jobs"), in: session)
    #expect(refused?.status == 429)
    #expect(reason(of: refused) == "rate_limited")
    scene.fleet.clock.advance(by: 1)
    #expect(try await client.send(SessionRequest(method: "GET", path: "/jobs"), in: session)?.status == 200)
    #expect(log.closeReasons.isEmpty)
  }
  #expect(
    scene.coordinator.queue.metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "request"]) == 1)
}

/// A directory read outside a session is charged to its signer once it verified and is authorized, as it is recorded
/// against replay: over budget it is refused 429 `rate_limited`, with how long to wait, counted as refused, and its
/// record rolled back, so the same bytes are answered once the wait is over. A copy refused as a
/// replay, which anyone who saw the request can send, charges nothing.
@Test(.timeLimit(.minutes(1))) func aDirectoryReadOutsideASessionIsChargedBeforeItIsRecorded() async throws {
  let scene = try await ServedScene()
  try await served(scene, requestsPerMinute: 60).test(.router) { client in
    let request = try scene.fleet.directoryRequest(rosterVersion: 2)
    #expect(try await client.post("/directory", request).status == .ok)
    for _ in 0..<5 { #expect(try await client.post("/directory", request).status == .conflict) }
    for _ in 1..<60 {
      #expect(
        try await client.post("/directory", try scene.fleet.directoryRequest(rosterVersion: 2)).status == .ok)
    }
    let overBudget = try scene.fleet.directoryRequest(rosterVersion: 2)
    let refused = try await client.post("/directory", overBudget)
    #expect(refused.status == .tooManyRequests)
    #expect(refused.problem?.reason == "rate_limited")
    #expect(refused.headers[.retryAfter] == "1")
    // Another identity's budget is its own.
    let other = try scene.fleet.directoryRequest(by: Fleet.agent, rosterVersion: 2)
    #expect(try await client.post("/directory", other).status == .ok)
    scene.fleet.clock.advance(by: 1)
    #expect(try await client.post("/directory", overBudget).status == .ok)
  }
  let metrics = scene.coordinator.queue.metrics
  #expect(metrics.value(MetricCatalog.directoryRequestsTotal, ["result": "accepted"]) == 62)
  #expect(metrics.value(MetricCatalog.directoryRequestsTotal, ["result": "refused"]) == 6)
  #expect(metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "request"]) == 1)
}

/// Copies of one signed read sent at the same time each pass the checks made before the read is recorded, so only the
/// one that wins the replay record may be charged: whoever captured a read can never spend its signer's budget by
/// sending copies of it.
@Test(.timeLimit(.minutes(1))) func copiesOfADirectoryReadSentAtOnceChargeItsSignerOnce() async throws {
  let scene = try await ServedScene()
  try await served(scene, requestsPerMinute: 60).test(.router) { client in
    let request = try scene.fleet.directoryRequest(rosterVersion: 2)
    let statuses = try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
      for _ in 0..<100 { group.addTask { try await client.post("/directory", request).status } }
      return try await group.reduce(into: [HTTPResponse.Status]()) { $0.append($1) }
    }
    #expect(statuses.filter { $0 == .ok }.count == 1)
    #expect(statuses.filter { $0 == .conflict }.count == 99)
    for index in 1..<60 {
      let fresh = try scene.fleet.directoryRequest(rosterVersion: 2)
      #expect(try await client.post("/directory", fresh).status == .ok, "read \(index)")
    }
    let overBudget = try await client.post("/directory", try scene.fleet.directoryRequest(rosterVersion: 2))
    #expect(overBudget.status == .tooManyRequests)
  }
}

/// A read refused `rate_limited` or `verification_busy` is logged once a minute where it is refused, never once per
/// read as `directory_request_refused`: the flood these refuse would otherwise write a line per request. Every other
/// refusal, such as a copy's, still is.
@Test(.timeLimit(.minutes(1))) func aReadRefusedForTheLimitsIsNotLoggedAsEveryRefusal() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.requestsPerMinute = 60
  settings.verificationsMaximum = 1
  let logger = Logger(label: "test") { _ in log }
  let limits = scene.coordinator.limits(settings, logger: logger)
  let key = scene.fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(
    log: log, rateLimitSettings: settings, limits: limits, responderKey: { _ in key }
  ).test(.router) { client in
    let first = try scene.fleet.directoryRequest(rosterVersion: 2)
    #expect(try await client.post("/directory", first).status == .ok)
    #expect(try await client.post("/directory", first).status == .conflict)
    for _ in 1..<60 {
      #expect(
        try await client.post("/directory", try scene.fleet.directoryRequest(rosterVersion: 2)).status == .ok)
    }
    for _ in 0..<10 {
      let refused = try await client.post("/directory", try scene.fleet.directoryRequest(rosterVersion: 2))
      #expect(refused.status == .tooManyRequests)
    }
    #expect(limits.verifications.take(.openSession))
    for _ in 0..<10 {
      let refused = try await client.post("/directory", try scene.fleet.directoryRequest(rosterVersion: 2))
      #expect(refused.status == .serviceUnavailable)
    }
    limits.verifications.give()
  }
  #expect(log.lines("directory_request_refused").map { $0["reason"]?.description } == ["replayed"])
  #expect(log.lines("rate_limited").count == 1)
  #expect(log.lines("verification_busy").count == 1)
}

/// While the coordinator runs as many checks of unauthenticated signatures as it allows, a hello and a directory read
/// outside a session are refused 503 `verification_busy`, unchecked, so nothing of them is recorded: once a check is
/// free, the same bytes are taken. Each refusal is counted by operation, and logged. A request inside a session, its
/// peer authenticated, takes none.
@Test(.timeLimit(.minutes(1))) func aCheckOverTheVerificationCapIsRefusedBusyAndRecordsNothing() async throws
{
  let scene = try await ServedScene()
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.verificationsMaximum = 1
  let logger = Logger(label: "test") { _ in log }
  let limits = scene.coordinator.limits(settings, logger: logger)
  let key = scene.fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(
    log: log, rateLimitSettings: settings, limits: limits, responderKey: { _ in key }
  ).test(.router) { client in
    let session = try await client.openSession(try scene.initiator())
    let hello = try scene.initiator().hello
    let request = try scene.fleet.directoryRequest(rosterVersion: 2)
    #expect(limits.verifications.take(.openSession))
    for (path, body) in [("/sessions", hello), ("/directory", request)] {
      let refused = try await client.post(path, body)
      #expect(refused.status == .serviceUnavailable, "\(path)")
      #expect(refused.problem?.reason == "verification_busy", "\(path)")
      #expect(refused.headers[.retryAfter] == "1", "\(path)")
    }
    let inSession = SessionRequest(
      method: "POST", path: "/directory", contentType: signedObjectMediaType,
      body: try scene.fleet.directoryRequest(rosterVersion: 2))
    #expect(try await client.send(inSession, in: session)?.status == 200)
    limits.verifications.give()
    #expect(try await client.post("/sessions", hello).status == .ok)
    #expect(try await client.post("/directory", request).status == .ok)
  }
  let metrics = scene.coordinator.queue.metrics
  #expect(metrics.value(MetricCatalog.verificationBusyTotal, ["operation": "openSession"]) == 1)
  #expect(metrics.value(MetricCatalog.verificationBusyTotal, ["operation": "readDirectory"]) == 1)
  #expect(
    log.lines("verification_busy").map { $0["operation"]?.description } == ["openSession", "readDirectory"])
}

/// A hello over its signer's handshake budget is refused 429 `rate_limited`, with how long to wait.
@Test(.timeLimit(.minutes(1))) func aHelloOverBudgetIsRefusedWithHowLongToWait() async throws {
  let scene = try await ServedScene()
  var settings = RateLimitSettings()
  settings.handshakesPerMinute = 2
  let key = scene.fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(rateLimitSettings: settings, responderKey: { _ in key }).test(
    .router
  ) {
    client in
    for _ in 0..<2 { #expect(try await client.post("/sessions", try scene.initiator().hello).status == .ok) }
    let refused = try await client.post("/sessions", try scene.initiator().hello)
    #expect(refused.status == .tooManyRequests)
    #expect(refused.problem?.reason == "rate_limited")
    #expect(refused.headers[.retryAfter] == "30")
  }
}

/// Each rate limit setting not at its default is logged as the application is made, and one out of its range is
/// refused, naming it and its range.
@Test(.timeLimit(.minutes(1))) func rateLimitSettingsAreLoggedWhenChangedAndRefusedOutOfRange() throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  var settings = RateLimitSettings()
  settings.handshakesPerMinute = 30
  settings.verificationsMaximum = 1
  _ = try coordinator.application(log: log, rateLimitSettings: settings)
  let changed = log.lines("coordinator_setting_changed")
  #expect(
    changed.map { $0["setting"]?.description } == ["rate_limit_handshakes_per_minute", "verifications_max"])
  #expect(changed.map { $0["value"]?.description } == ["30", "1"])
  #expect(
    changed.map { $0["default"]?.description } == ["12", "\(RateLimitSettings().verificationsMaximum)"])
  settings.requestsPerMinute = 59
  #expect {
    _ = try coordinator.application(rateLimitSettings: settings)
  } throws: { error in
    (error as? RateLimitSettings.OutOfRange).map(String.init(describing:))
      == "rate_limit_requests_per_minute is 59; it must be from 60 to 6000"
  }
}

/// The authority's roster, roster checkpoint, clock reset and relay admission record outside a session each take one
/// of the verifications
/// nothing has authenticated yet for the check of their signatures: while none is free, each is refused 503
/// `verification_busy`, unchecked, so nothing of it is recorded, and once one is free the same bytes are taken. Each
/// refusal is counted by operation. Inside a session, its peer authenticated, each takes none.
@Test(.timeLimit(.minutes(1))) func anAuthorityPublicationOutsideASessionTakesAVerification() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  var settings = RateLimitSettings()
  settings.verificationsMaximum = 1
  let limits = scene.coordinator.limits(settings)
  let key = fleet.key(SessionScene.coordinatorID)
  let app = try scene.coordinator.application(
    rateLimitSettings: settings, limits: limits, responderKey: { _ in key })
  try await app.test(.router) { client in
    let session = try await client.openSession(try scene.initiator())
    let version = try scene.held.roster.rosterVersion
    // The relay admission record before the roster that replaces the one it names.
    let publications = [
      ("/roster/checkpoint", try fleet.checkpoint(of: try scene.held.roster)),
      ("/nodes/\(Fleet.mac)/clock-reset", try fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 600)),
      ("/relay/admission", try fleet.relayAdmission(of: try scene.held.roster)),
      ("/roster", try scene.successor { $0.minimumEngineVersion = "0.0.2" }),
    ]
    #expect(limits.verifications.take(.openSession))
    for (path, object) in publications {
      let refused = try await client.put(path, object)
      #expect(refused.status == .serviceUnavailable, "\(path)")
      #expect(refused.problem?.reason == "verification_busy", "\(path)")
      #expect(refused.headers[.retryAfter] == "1", "\(path)")
    }
    #expect(try scene.held.roster.rosterVersion == version)
    limits.verifications.give()
    for (path, object) in publications {
      #expect(try await client.put(path, object).status == .ok, "\(path)")
    }
    #expect(try scene.held.roster.rosterVersion == version + 1)

    // Inside the session, with no verification free, each is answered all the same.
    #expect(limits.verifications.take(.openSession))
    let inSession = [
      ("/roster/checkpoint", try fleet.checkpoint(of: try scene.held.roster)),
      (
        "/nodes/\(Fleet.linux)/clock-reset",
        try fleet.clockReset(for: Fleet.linux, replaces: Fleet.start + 600)
      ),
      ("/relay/admission", try fleet.relayAdmission(of: try scene.held.roster)),
      ("/roster", try scene.successor { $0.minimumEngineVersion = "0.0.3" }),
    ]
    for (path, object) in inSession {
      let request = SessionRequest(
        method: "PUT", path: path, contentType: signedObjectMediaType, body: object)
      #expect(try await client.send(request, in: session)?.status == 200, "\(path)")
    }
    #expect(try scene.held.roster.rosterVersion == version + 2)
  }
  let metrics = scene.coordinator.queue.metrics
  let publications = [
    "publishRoster", "publishRosterCheckpoint", "publishClockReset", "publishRelayAdmission",
  ]
  for operation in publications {
    #expect(metrics.value(MetricCatalog.verificationBusyTotal, ["operation": operation]) == 1, "\(operation)")
  }
}

/// A clock reset naming the coordinator itself outside a session takes one of the verifications too: while none is
/// free it is refused 503 `verification_busy` and its clock keeps the mark, and once one is free the same bytes are
/// applied.
@Test(.timeLimit(.minutes(1))) func theCoordinatorsOwnResetOutsideASessionTakesAVerification() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  guard
    case .pinned = try await coordinator.queue.pinCoordinatorIdentity(
      nodeID: Fleet.otherMac, publicKey: fleet.key(Fleet.otherMac).publicKey, requestID: UUID())
  else { throw CoordinatorTestError.unexpected }
  let mark = Fleet.start + 3_600
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  fleet.clock.advance(by: -3_600)
  var settings = RateLimitSettings()
  settings.verificationsMaximum = 1
  let limits = coordinator.limits(settings)
  let own = try fleet.clockReset(for: Fleet.otherMac, replaces: mark)
  try await coordinator.application(rateLimitSettings: settings, limits: limits).test(.router) { client in
    #expect(limits.verifications.take(.openSession))
    let refused = try await client.put("/nodes/\(Fleet.otherMac)/clock-reset", own)
    #expect(refused.status == .serviceUnavailable)
    #expect(refused.problem?.reason == "verification_busy")
    #expect(coordinator.clockGuard.status.highWater == mark)
    limits.verifications.give()
    #expect(try await client.put("/nodes/\(Fleet.otherMac)/clock-reset", own).status == .ok)
    #expect(coordinator.clockGuard.status.highWater == Fleet.start)
  }
  let metrics = coordinator.queue.metrics
  #expect(metrics.value(MetricCatalog.verificationBusyTotal, ["operation": "publishClockReset"]) == 1)
}

/// The roster, its checkpoint and a clock reset are signed by the vault node with the console's presence, as the
/// roster's authority: none is charged to the vault node's request budget, which it spends as an identity. Spent, the
/// vault node's own reads are refused, and its authority's publications still taken.
@Test(.timeLimit(.minutes(1))) func theAuthorityIsNeverChargedToItsSignersBudget() async throws {
  let coordinator = try Coordinator(published: false, trust: .production)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  var settings = RateLimitSettings()
  settings.requestsPerMinute = 60
  try await coordinator.application(rateLimitSettings: settings).test(.router) { client in
    for index in 0..<60 {
      let read = try fleet.directoryRequest(by: Fleet.vault)
      #expect(try await client.post("/directory", read).status == .ok, "read \(index)")
    }
    let spent = try await client.post("/directory", try fleet.directoryRequest(by: Fleet.vault))
    #expect(spent.status == .tooManyRequests)
    let next = try fleet.successor(of: fleet.roster) { $0.minimumEngineVersion = "0.0.2" }
    #expect(try await client.put("/roster", next.encoded).status == .ok)
    #expect(try await client.put("/roster/checkpoint", try fleet.checkpoint(of: next)).status == .ok)
    let reset = try fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 600, rosterVersion: 2)
    #expect(try await client.put("/nodes/\(Fleet.mac)/clock-reset", reset).status == .ok)
  }
  #expect(
    coordinator.queue.metrics.value(MetricCatalog.rateLimitRefusalsTotal, ["scope": "request"]) == 1)
}
