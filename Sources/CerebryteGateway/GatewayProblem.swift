import CerebryteGatewayAPI
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import Foundation

/// Why the gateway refused a hello, a frame or a request (docs/spec/gateway.md, "Refusals"). Every reason is one the
/// control API already answers, with the status and wait the coordinator gives it, and a test holds the two mappings
/// equal: a client reads a refusal from either the same way. Two kinds are the gateway's own: a start's model request
/// refused for its own reasons, with the statuses docs/spec/gateway.md, "Reasons", gives them, and a start over
/// capacity, a 503 the client waits out, where the coordinator's `over_capacity` is a node's 409.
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
  /// A query that breaks a rule of its operation, which `detail` names.
  case invalidQuery(detail: String)
  /// A request for no operation of the gateway's API, or for a model request that is not the peer's.
  case notFound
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
    case .session(.rateLimited): "rate_limited"
    case .session(.verificationBusy): "verification_busy"
    case .session(.relayNotAllowed): "relay_not_allowed"
    case .sessionUnavailable: "session_unavailable"
    case .clockRefused(let reason): reason
    case .rosterStale: SignedObjectRejection.rosterStale.rawValue
    case .denied(let denial): denial.rawValue
    case .invalidBody: "invalid_body"
    case .modelRequest(let rejection): rejection.reason
    case .overCapacity: "over_capacity"
    case .invalidQuery: "invalid_query"
    case .bodyTooLarge: "body_too_large"
    case .notFound: "not_found"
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
    case .bodyTooLarge: 413
    case .session(.rateLimited): 429
    case .session(.rosterUnavailable), .session(.capacity), .session(.verificationBusy), .sessionUnavailable,
      .clockRefused, .rosterStale, .overCapacity:
      503
    case .responseTooLarge, .internalError: 500
    }
  }

  /// Seconds the client waits before sending again: for a 503, and for a request over its identity's budget. A check
  /// refused as too many run is over within moments, so it is sent again soonest.
  var retryAfterSeconds: Int64? {
    switch self {
    case .session(.rateLimited(let seconds)): seconds
    case .session(.verificationBusy): 1
    default: status == 503 ? Self.retryAfter : nil
    }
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

  var problem: Components.Schemas.Problem {
    Components.Schemas.Problem(reason: reason, detail: detail, reservation: reservation)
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
