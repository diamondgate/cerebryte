import CerebryteMetrics
import CerebryteSession
import CerebryteTestSupport
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import OpenAPIRuntime
import Testing

@testable import CerebryteCoordinator

// `require_sessions` (docs/operations.md, "Coordinator settings"; docs/spec/session.md, "Use"): while sessions are
// required, each operation a session may carry is refused outside one, from its operation alone, but for the signed
// directory read and the authority's roster, roster checkpoint and clock reset, which are answered outside a session
// whatever the setting.

/// The operations a session may carry that are answered outside one while sessions are required.
private let answeredOutside: Set<String> = [
  "readDirectory", "publishRoster", "publishRosterCheckpoint", "publishClockReset",
]

/// The operations a session may carry that are refused outside one while sessions are required.
private let refusedOutside: Set<String> = [
  "submitJob", "cancelJob", "claimJob", "startAttempt", "reportAttemptResult", "reportHeartbeat",
  "reportNodeMetrics", "setSchedulingTuning", "publishPrekey",
]

/// `template` with a value for each of its parameters.
private func path(_ template: String) -> String {
  template.replacingOccurrences(of: "{attempt}", with: "1")
    .replacingOccurrences(of: "{jobId}", with: "0f")
    .replacingOccurrences(of: "{nodeId}", with: Fleet.mac)
}

/// With sessions required, each operation a session may carry is refused `session_required` outside one before
/// anything of its body is read: its body fails as soon as it is read, which would be answered `body_unreadable`. The
/// decided exceptions read theirs. Without the setting, each one reads its body.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func outsideASessionEachOperationASessionMayCarryIsRefusedBeforeItsBodyIsReadWhileSessionsAreRequired(
  required: Bool
) async throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let api = CoordinatorAPI(
    queue: coordinator.queue, clock: testClock(coordinator.clockGuard), sessions: nil,
    limits: coordinator.limits(), requiresSessions: required, logger: logger)
  let handlers = RecordedHandlers()
  try api.registerHandlers(
    on: RecordingTransport(transport: Router(), recorded: handlers), middlewares: [ErrorHandlingMiddleware()])
  var reasons: [String: String] = [:]
  for (route, rule) in RecordedHandlers.routes where rule.use == .optional {
    let concrete = path(route.path)
    let match = try #require(handlers.match(route.method, concrete), "\(concrete)")
    let (stream, continuation) = AsyncThrowingStream<ArraySlice<UInt8>, any Error>.makeStream()
    continuation.finish(throwing: CancellationError())
    let (response, body) = try await match.handler(
      HTTPRequest(
        method: route.method, scheme: nil, authority: nil, path: concrete,
        headerFields: [.contentType: signedObjectMediaType]),
      HTTPBody(stream, length: .unknown, iterationBehavior: .single), match.metadata)
    let bytes = try await Data(collecting: try #require(body), upTo: 1 << 16)
    let reason = try JSONDecoder().decode(Problem.self, from: bytes).reason
    #expect(response.status.code == (reason == "session_required" ? 401 : 400), "\(rule.operation)")
    reasons[rule.operation] = reason
  }
  #expect(Set(reasons.keys) == answeredOutside.union(refusedOutside))
  #expect(SessionRequirement.refusedOutsideSessions == refusedOutside)
  for (operation, reason) in reasons {
    let refused = required && refusedOutside.contains(operation)
    #expect(reason == (refused ? "session_required" : "body_unreadable"), "\(operation)")
    #expect(
      coordinator.queue.metrics.value(MetricCatalog.sessionRequiredTotal, ["operation": operation])
        == (refused ? 1 : nil), "\(operation)")
  }
  let lines = log.lines("session_required")
  #expect(Set(lines.compactMap { $0["operation"]?.description }) == (required ? refusedOutside : []))
  #expect(lines.allSatisfy { $0["suppressed"]?.description == "0" })
}

/// With sessions required, a signed request is answered inside a session and refused outside one, the claim long-poll
/// among them. The directory read, the authority's publications, the health check, the session operations and
/// enrollment are answered outside a session.
@Test(.timeLimit(.minutes(1))) func withSessionsRequiredASignedRequestIsAnsweredInASessionOnly()
  async throws
{
  let scene = try await ServedScene()
  let fleet = scene.fleet
  let key = fleet.key(SessionScene.coordinatorID)
  try await scene.coordinator.application(requireSessions: true, responderKey: { _ in key }).test(.router) {
    client in
    let spec = try fleet.jobSpec()
    for (path, object) in [("/jobs", spec), ("/attempts/claim", try fleet.claim(waitSeconds: 20))] {
      let outside = try await client.post(path, object)
      #expect(outside.status == .unauthorized, "\(path)")
      #expect(outside.problem?.reason == "session_required", "\(path)")
    }
    let session = try await client.openSession(try scene.initiator())
    let submit = SessionRequest(method: "POST", path: "/jobs", contentType: signedObjectMediaType, body: spec)
    let inside = try await client.send(submit, in: session)
    #expect(inside?.status == 201)

    #expect(try await client.post("/directory", try fleet.directoryRequest(rosterVersion: 2)).status == .ok)
    let successor = try scene.successor { $0.minimumEngineVersion = "0.1.2" }
    #expect(try await client.put("/roster", successor).status == .ok)
    let checkpoint = try fleet.checkpoint(of: try scene.held.roster)
    #expect(try await client.put("/roster/checkpoint", checkpoint).status == .ok)
    #expect(
      try await client.put(
        "/nodes/\(Fleet.mac)/clock-reset", try fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 600)
      ).status == .ok)
    #expect(try await client.execute(uri: "/health", method: .get).status == .ok)
    #expect(try await client.execute(uri: "/sessions/responder", method: .get).status == .ok)
    #expect(try await client.execute(uri: "/enrollment/authority", method: .get).status == .notFound)
  }
}

/// A refusal is counted every time and logged at most once a minute per operation, with the refusals not logged
/// since: anyone can send one, as often as they like.
@Test(.timeLimit(.minutes(1))) func refusalsOutsideASessionAreLoggedOnceAMinutePerOperation() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let log = CapturedLog()
  try await coordinator.application(log: log, requireSessions: true).test(.router) { client in
    var statuses: [HTTPResponse.Status] = []
    for _ in 0..<3 { statuses.append(try await client.post("/jobs", try fleet.jobSpec()).status) }
    statuses.append(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status)
    fleet.clock.advance(by: 60)
    statuses.append(try await client.post("/jobs", try fleet.jobSpec()).status)
    #expect(statuses == Array(repeating: .unauthorized, count: 5))
  }
  #expect(
    log.lines("session_required").map { [$0["operation"], $0["suppressed"]].map { $0?.description } } == [
      ["submitJob", "0"], ["reportHeartbeat", "0"], ["submitJob", "2"],
    ])
  let metrics = coordinator.queue.metrics
  #expect(metrics.value(MetricCatalog.sessionRequiredTotal, ["operation": "submitJob"]) == 4)
  #expect(metrics.value(MetricCatalog.sessionRequiredTotal, ["operation": "reportHeartbeat"]) == 1)
}

/// Requiring sessions is logged as a setting changed; off, the default, it is not.
@Test(.timeLimit(.minutes(1))) func requiringSessionsIsLoggedAsASettingChanged() throws {
  let coordinator = try Coordinator()
  let log = CapturedLog()
  _ = try coordinator.application(log: log)
  #expect(log.lines("coordinator_setting_changed").isEmpty)
  _ = try coordinator.application(log: log, requireSessions: true)
  let changed = log.lines("coordinator_setting_changed")
  #expect(changed.map { $0["setting"]?.description } == ["require_sessions"])
  #expect(changed.map { $0["value"]?.description } == ["on"])
  #expect(changed.map { $0["default"]?.description } == ["off"])
}
