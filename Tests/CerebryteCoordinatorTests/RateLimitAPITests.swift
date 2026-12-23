import CerebryteMetrics
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator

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

/// A directory read outside a session is charged to its signer once it is answered: over budget it is refused 429
/// `rate_limited`, with how long to wait. A copy refused as a replay, which anyone who saw the request can send,
/// charges nothing.
@Test(.timeLimit(.minutes(1))) func aDirectoryReadOutsideASessionIsChargedOnceAnswered() async throws {
  let scene = try await ServedScene()
  try await served(scene, requestsPerMinute: 60).test(.router) { client in
    let request = try scene.fleet.directoryRequest(rosterVersion: 2)
    #expect(try await client.post("/directory", request).status == .ok)
    for _ in 0..<5 { #expect(try await client.post("/directory", request).status == .conflict) }
    for _ in 1..<60 {
      #expect(
        try await client.post("/directory", try scene.fleet.directoryRequest(rosterVersion: 2)).status == .ok)
    }
    let refused = try await client.post("/directory", try scene.fleet.directoryRequest(rosterVersion: 2))
    #expect(refused.status == .tooManyRequests)
    #expect(refused.problem?.reason == "rate_limited")
    #expect(refused.headers[.retryAfter] == "1")
    // Another identity's budget is its own.
    let other = try scene.fleet.directoryRequest(by: Fleet.agent, rosterVersion: 2)
    #expect(try await client.post("/directory", other).status == .ok)
  }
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
  _ = try coordinator.application(log: log, rateLimitSettings: settings)
  let changed = log.lines("coordinator_setting_changed")
  #expect(changed.map { $0["setting"]?.description } == ["rate_limit_handshakes_per_minute"])
  #expect(changed.first?["value"]?.description == "30")
  #expect(changed.first?["default"]?.description == "12")
  settings.requestsPerMinute = 59
  #expect {
    _ = try coordinator.application(rateLimitSettings: settings)
  } throws: { error in
    (error as? RateLimitSettings.OutOfRange).map(String.init(describing:))
      == "rate_limit_requests_per_minute is 59; it must be from 60 to 6000"
  }
}
