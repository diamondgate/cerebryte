import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteGateway

// The gateway's refusals are the coordinator's: the same status, reason, wait and session response for each.

/// Every refusal of a session table, a handshake's for each of its reasons and a frame's for each of its.
let everySessionRefusal: [SessionRefusal] =
  [
    .rosterUnavailable, .capacity, .unknown, .verificationBusy, .relayNotAllowed, .responderUnavailable,
    .rateLimited(retryAfterSeconds: 7),
  ]
  + SignedObjectRejection.allCases.map { .handshake(.object($0)) }
  + StrictJSONBodyError.allCases.map { .handshake(.body($0)) }
  + FrameRejection.allCases.map { .handshake(.frame($0)) }
  + FrameRejection.allCases.map { .frame($0) }
  + [
    SessionRejection.signersNotAuthorized, .responderMismatch, .responderNotRouting, .responderNotServing,
    .initiatorMismatch, .suiteMismatch, .transcriptMismatch, .invalidPublicKey, .invalidEncapsulation,
    .pendingEnded, .keyGenerationFailed, .signingFailed, .sealingFailed,
  ].map { .handshake(listed($0)) }

/// `rejection`, once an exhaustive switch has named its case: a case added to ``SessionRejection`` does not compile
/// here until it is named, and so listed above.
private func listed(_ rejection: SessionRejection) -> SessionRejection {
  switch rejection {
  case .object, .body, .frame, .signersNotAuthorized, .responderMismatch, .responderNotRouting,
    .responderNotServing, .initiatorMismatch, .suiteMismatch, .transcriptMismatch, .invalidPublicKey,
    .invalidEncapsulation, .pendingEnded, .keyGenerationFailed, .signingFailed, .sealingFailed:
    rejection
  }
}

/// Each of the gateway's own refusals beside the coordinator's that answers the same.
private let answers: [(GatewayProblem, APIProblem)] =
  everySessionRefusal.map { (.session($0), APIProblem($0)) }
  + [
    (.sessionUnavailable, .sessionUnavailable), (.rosterStale, .queue(.object(.rosterStale))),
    (.notFound, .queue(.notFound)), (.overCapacity, .queue(.overCapacity)), (.bodyTooLarge, .bodyTooLarge),
    (.responseTooLarge, .responseTooLarge), (.storeUnavailable, .queue(.storeUnavailable)),
    (.internalError, .unrepresentable),
    (.invalidBody(detail: "unknown_member metadata"), .queue(.invalidBody("unknown_member metadata"))),
    (.invalidQuery(detail: "offset past the reply"), .queue(.invalidQuery("offset past the reply"))),
  ]
  + SignedObjectRejection.allCases.map { (.modelRequest(.object($0)), .queue(.object($0))) }
  + ClockState.allCases.compactMap(\.refusalReason).map {
    (.clockRefused(reason: $0), .clockRefused(reason: $0))
  }
  + AuthorizationDenial.allCases.map { (.denied($0), .queue(.permissionDenied($0))) }

@Test(.timeLimit(.minutes(1))) func everyRefusalIsAnsweredAsTheCoordinatorAnswersIt() {
  for (gateway, coordinator) in answers {
    #expect(gateway.status == coordinator.status, "\(gateway)")
    #expect(gateway.reason == coordinator.reason, "\(gateway)")
    #expect(gateway.retryAfterSeconds == coordinator.response.headers.Retry_hyphen_After, "\(gateway)")
    #expect(sameAnswer(gateway.sessionResponse, SessionDispatcher.problem(coordinator)), "\(gateway)")
  }
  #expect(answers.count > 80)
}

/// Whether two session responses say the same: status, content type, and a body of the same JSON, whatever the
/// order of its members, which a JSON encoder does not fix once there are two.
private func sameAnswer(_ one: SessionResponse, _ other: SessionResponse) -> Bool {
  guard one.status == other.status, one.contentType == other.contentType else { return false }
  guard !one.body.isEmpty || !other.body.isEmpty else { return true }
  guard let first = try? JSONSerialization.jsonObject(with: one.body) as? NSDictionary,
    let second = try? JSONSerialization.jsonObject(with: other.body) as? NSDictionary
  else { return false }
  return first == second
}

/// The listing's refusal for no `model.invoke` binding at all is the control API's for a grant not held.
@Test(.timeLimit(.minutes(1))) func aGrantNotHeldIsRefusedAsTheControlAPIRefusesIt() {
  #expect(GatewayProblem.denied(.permissionNotGranted).status == 403)
  #expect(GatewayProblem.denied(.permissionNotGranted).reason == "permission_not_granted")
}

/// A start's own refusals have the statuses docs/spec/gateway.md, "Reasons", gives them, and `max_cost_exceeded`
/// names its reservation; a start over capacity is 409 `over_capacity`, as the coordinator answers a node's, and
/// names no wait: the client backs off on its own.
@Test(.timeLimit(.minutes(1))) func aStartsOwnRefusalsAreAnsweredAsTheSpecGivesThem() throws {
  let own: [(ModelRequestRejection, Int)] = [
    (.body(.malformedBody), 400), (.body(.unknownField), 400), (.invalidBody, 400),
    (.requestDigestMismatch, 400),
    (.signerNotPeer, 403), (.maxCostExceeded(reservation: 12), 409), (.bodyTooLarge, 413),
  ]
  for (rejection, status) in own {
    #expect(GatewayProblem.modelRequest(rejection).status == status, "\(rejection)")
    #expect(GatewayProblem.modelRequest(rejection).reason == rejection.reason, "\(rejection)")
  }
  let over = GatewayProblem.modelRequest(.maxCostExceeded(reservation: 12))
  let body = try JSONSerialization.jsonObject(with: over.sessionResponse.body) as? NSDictionary
  #expect(body == ["reason": "max_cost_exceeded", "reservation": 12])
  #expect(GatewayProblem.overCapacity.status == 409)
  #expect(GatewayProblem.overCapacity.reason == "over_capacity")
  #expect(GatewayProblem.overCapacity.retryAfterSeconds == nil)
}

/// A start past its peer's starts a minute, and a usage read past its reads a minute, is 429 `rate_limited`, waiting
/// as Retry-After says; a start past a budget is 429 `quota_exceeded`, naming the budget and when it resets, with no
/// Retry-After: waiting a few seconds does not help.
@Test(.timeLimit(.minutes(1))) func aStartPastItsRateOrABudgetIsTooManyRequests() throws {
  for rate in [
    GatewayProblem.startsRateLimited(retryAfterSeconds: 3), .usageReadsRateLimited(retryAfterSeconds: 3),
  ] {
    #expect(rate.status == 429)
    #expect(rate.reason == "rate_limited")
    #expect(rate.retryAfterSeconds == 3)
    #expect(rate.response.headers.Retry_hyphen_After == 3)
    #expect(
      try JSONSerialization.jsonObject(with: rate.sessionResponse.body) as? NSDictionary == [
        "reason": "rate_limited"
      ])
  }
  for budget in Budget.allCases {
    let quota = GatewayProblem.quotaExceeded(
      budget: budget, resetsAt: 1_801_440_000, fleetResetsAt: 1_801_440_000)
    #expect(quota.status == 429)
    #expect(quota.reason == "quota_exceeded")
    #expect(quota.retryAfterSeconds == nil)
    #expect(quota.response.headers.Retry_hyphen_After == nil)
    let body = try JSONSerialization.jsonObject(with: quota.sessionResponse.body) as? NSDictionary
    #expect(body == ["reason": "quota_exceeded", "budget": budget.rawValue, "resets_at": 1_801_440_000])
  }
  #expect(Budget.allCases.map(\.rawValue) == ["device_day", "device_month", "fleet_month"])
  #expect(GatewayProblem.overCapacity.budget == nil)
}
