import CerebryteGatewayAPI
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import Foundation

/// Why the gateway refused a hello, a frame or a request (docs/spec/gateway.md, "Refusals"). Every reason is one the
/// control API already answers, with the status and wait the coordinator gives it, and a test holds the two mappings
/// equal: a client reads a refusal from either the same way. Only a start's model request refused for its own reasons
/// is the gateway's own, with the statuses docs/spec/gateway.md, "Reasons", gives them.
enum GatewayProblem: Error, Equatable {
  /// The session table refused the hello or the frame.
  case session(SessionRefusal)
  /// The gateway answers no session now: its roster entry does not let it serve, or its roster is past the bound.
  case sessionUnavailable
  /// The gateway's clock refuses new work, for `reason`: `clock_behind`, `clock_unconfirmed` or `clock_quarantined`
  /// (docs/spec/time.md, "States").
  case clockRefused(reason: String)
  /// The gateway's roster is past its freshness bound.
  case rosterStale
  /// The peer's grants do not allow the request, for this reason of the evaluator's.
  case denied(AuthorizationDenial)
  /// A request's body breaks a rule of its own, which `detail` names: a provider request the route does not allow
  /// (``ProviderBodyRefusal``), for one.
  case invalidBody(detail: String)
  /// A frame over the largest a frame may be.
  case bodyTooLarge
  /// A start's model request refused (docs/spec/gateway.md, "Verification").
  case modelRequest(ModelRequestRejection)
  /// A start while the gateway holds as many model requests as it may, for the peer or for all.
  case overCapacity
  /// A start past `model_starts_per_minute` for its peer, which may start one more in this many seconds.
  case startsRateLimited(retryAfterSeconds: Int64)
  /// A usage read past `model_usage_reads_per_minute` for its peer, which may read once more in this many seconds.
  case usageReadsRateLimited(retryAfterSeconds: Int64)
  /// A start whose reservation does not fit `budget`, which starts again at the Unix second `resetsAt`
  /// (docs/spec/gateway.md, "Budgets"); and when it does not fit the gateway's own month either, named or not, when
  /// that resets, which the answer does not carry.
  case quotaExceeded(budget: Budget, resetsAt: Int64, fleetResetsAt: Int64?)
  /// A query that breaks a rule of its operation, which `detail` names.
  case invalidQuery(detail: String)
  /// A request for no operation of the gateway's API, or for a model request that is not the peer's.
  case notFound
  /// The gateway's database could not be read.
  case storeUnavailable
  /// A response too large for a frame.
  case responseTooLarge
  /// A handler answered nothing the API defines: a build defect.
  case internalError

  /// Seconds a client waits before retrying a 503, as the control API's.
  static let retryAfter: Int64 = 5

  var reason: String {
    switch self {
    case .session(.rosterUnavailable): "roster_unavailable"
    case .session(.capacity): "session_capacity"
    case .session(.handshake(let rejection)): rejection.reason
    case .session(.unknown): "session_unknown"
    case .session(.frame(let rejection)): rejection.answered
    case .session(.rateLimited), .startsRateLimited, .usageReadsRateLimited: "rate_limited"
    case .session(.verificationBusy): "verification_busy"
    case .session(.relayNotAllowed): "relay_not_allowed"
    case .session(.responderUnavailable): "responder_unavailable"
    case .sessionUnavailable: "session_unavailable"
    case .clockRefused(let reason): reason
    case .rosterStale: SignedObjectRejection.rosterStale.rawValue
    case .denied(let denial): denial.rawValue
    case .invalidBody: "invalid_body"
    case .modelRequest(let rejection): rejection.reason
    case .overCapacity: "over_capacity"
    case .quotaExceeded: "quota_exceeded"
    case .invalidQuery: "invalid_query"
    case .bodyTooLarge: "body_too_large"
    case .notFound: "not_found"
    case .storeUnavailable: "store_unavailable"
    case .responseTooLarge: "response_too_large"
    case .internalError: "internal_error"
    }
  }

  var status: Int {
    switch self {
    case .session(.handshake(let rejection)): Self.status(of: rejection)
    case .session(.frame), .invalidBody, .invalidQuery: 400
    case .modelRequest(let rejection): Self.status(of: rejection)
    case .session(.unknown): 401
    case .session(.relayNotAllowed), .denied: 403
    case .notFound: 404
    case .overCapacity: 409
    case .bodyTooLarge: 413
    case .session(.rateLimited), .startsRateLimited, .usageReadsRateLimited, .quotaExceeded: 429
    case .session(.rosterUnavailable), .session(.capacity), .session(.verificationBusy),
      .session(.responderUnavailable), .sessionUnavailable, .clockRefused, .rosterStale, .storeUnavailable:
      503
    case .responseTooLarge, .internalError: 500
    }
  }

  /// Seconds the client waits before sending again: for a 503, and for a request or a start over its identity's
  /// rate. A check refused as too many run is over within moments, so it is sent again soonest. A start over a budget
  /// names when the budget resets instead.
  var retryAfterSeconds: Int64? {
    switch self {
    case .session(.rateLimited(let seconds)), .startsRateLimited(let seconds),
      .usageReadsRateLimited(let seconds):
      seconds
    case .session(.verificationBusy): 1
    default: status == 503 ? Self.retryAfter : nil
    }
  }

  /// The whole seconds of `wait`, rounded up, at least one: what a refusal over an identity's rate waits.
  static func seconds(toWait wait: Duration) -> Int64 {
    let (seconds, attoseconds) = wait.components
    return max(1, seconds + (attoseconds > 0 ? 1 : 0))
  }

  /// A handshake message's own checks as a signed request's; its body and the transcript 400; who signed it 403.
  private static func status(of rejection: SessionRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .body, .invalidPublicKey, .invalidEncapsulation, .frame, .transcriptMismatch, .suiteMismatch: 400
    case .signersNotAuthorized, .responderMismatch, .responderNotRouting, .responderNotServing,
      .initiatorMismatch:
      403
    case .pendingEnded: 401
    case .keyGenerationFailed, .signingFailed, .sealingFailed: 500
    }
  }

  /// As docs/spec/gateway.md, "Reasons", gives them: the object's own checks as a signed request's.
  private static func status(of rejection: ModelRequestRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .body, .invalidBody, .requestDigestMismatch: 400
    case .signerNotPeer: 403
    case .maxCostExceeded: 409
    case .bodyTooLarge: 413
    }
  }

  private static func status(of rejection: SignedObjectRejection) -> Int {
    switch rejection {
    case .malformed, .unsupportedProtocolVersion, .protocolVersionBelowFloor, .signerListMismatch,
      .unknownSuite, .suiteBelowFloor, .unexpectedObjectType, .bodyDigestMismatch, .lifetimeTooLong,
      .notYetValid, .expired:
      400
    case .invalidSignature, .unknownSigner, .unsupportedSignerReference, .developmentSignerNotAccepted,
      .presenceSignerMismatch:
      401
    case .wrongFleet, .wrongAudience, .staleEpoch, .signerNotActive, .signerExpired: 403
    case .replayed, .notRecorded: 409
    case .rosterStale, .replayStoreUnavailable: 503
    case .checkedByAnotherVerifier: 500
    }
  }

  /// The rule a refusal of a request's body or query names; nil for every other refusal.
  var detail: String? {
    switch self {
    case .invalidBody(let detail), .invalidQuery(let detail): detail
    default: nil
    }
  }

  /// The reservation a start refused `max_cost_exceeded` was over its `max_cost` with; nil for every other refusal.
  var reservation: Int64? {
    guard case .modelRequest(.maxCostExceeded(let reservation)) = self else { return nil }
    return Int64(exactly: reservation)
  }

  /// The budget a start refused `quota_exceeded` does not fit, and when it resets; nil for every other refusal.
  var budget: (name: String, resetsAt: Int64)? {
    guard case .quotaExceeded(let budget, let resetsAt, _) = self else { return nil }
    return (budget.rawValue, resetsAt)
  }

  var problem: Components.Schemas.Problem {
    Components.Schemas.Problem(
      reason: reason, detail: detail, reservation: reservation, budget: budget?.name,
      resets_at: budget?.resetsAt)
  }

  var response: Components.Responses.Problem {
    Components.Responses.Problem(headers: .init(Retry_hyphen_After: retryAfterSeconds), body: .json(problem))
  }

  /// The problem as a session response: its status and its JSON body.
  var sessionResponse: SessionResponse {
    guard let encoded = try? JSONEncoder().encode(problem)
    else {
      return SessionResponse(status: status)
    }
    return SessionResponse(status: status, contentType: "application/json; charset=utf-8", body: encoded)
  }
}
