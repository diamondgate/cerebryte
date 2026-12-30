import CerebryteAPI
import CerebryteEnrollment
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import OpenAPIRuntime

/// Why the API refused a request: the queue's reasons, plus what only the HTTP layer can tell.
enum APIProblem: Error {
  case queue(QueueRejection)
  /// A heartbeat or directory request refused after its signatures verified, with the rosters its reply would
  /// have carried, and for a heartbeat refused `stale_heartbeat` the reset it would have relayed.
  case refusedWithRosters(QueueRejection, RosterDelivery, clockReset: Data?, clock: ExchangeTimes? = nil)
  /// A `clock-reset` naming the coordinator that its own clock guard refused to apply.
  case clockResetRefused(ClockResetRefusal)
  /// A read with no session-authenticated peer.
  case sessionRequired
  /// The coordinator has no identity to answer sessions as.
  case sessionUnavailable
  /// A frame of a session the coordinator does not hold.
  case sessionUnknown
  /// As many sessions are held as the coordinator allows, or as many pending.
  case sessionCapacity
  /// An operation that never travels in a session, asked inside one.
  case sessionNotAllowed
  /// An operation not answered from the origin it came from, inside a session or outside one
  /// (``SessionRoute/admits(from:inSession:)``).
  case transportNotAllowed
  /// A hello through a relay from an identity whose roster entry has no `client` mark.
  case relayNotAllowed
  /// A request or hello over its identity's budget, to be sent again after the seconds given.
  case rateLimited(retryAfterSeconds: Int64)
  /// A hello or a finish refused, for the reason of the check it failed.
  case handshake(SessionRejection)
  /// A frame refused; its session ended only when the frame had opened.
  case frame(FrameRejection)
  /// A session's response too large for a frame.
  case responseTooLarge
  case bodyTooLarge
  case bodyUnreadable
  case unsupportedMediaType
  /// The queue returned a value the spec cannot express: a build defect.
  case unrepresentable
  /// The coordinator's clock refuses new work, for `reason`: `clock_behind`, `clock_unconfirmed` or
  /// `clock_quarantined` (docs/spec/time.md, "States").
  case clockRefused(reason: String)
  /// A gateway link's sign-in refused, for the reason of the check it failed (docs/spec/link.md, "The sign-in"). Its
  /// Problem answers the sign-in on the link, never an HTTP request.
  case gatewaySignIn(GatewaySignInRejection)
  /// A routed hello or frame its responder could not be asked or did not answer, or answered with what is neither an
  /// answer nor a Problem (docs/spec/session.md, "Routed sessions").
  case responderUnavailable
  /// A routed session's responder refused a hello or a frame with this status and Problem, passed back
  /// (``RoutedProblem``).
  case routed(RoutedProblem)

  /// Seconds a client waits before retrying a 503.
  static let retryAfter: Int64 = 5

  var reason: String {
    switch self {
    case .queue(let rejection), .refusedWithRosters(let rejection, _, _, _): rejection.reason
    case .clockResetRefused(let refusal): refusal.rawValue
    case .sessionRequired: "session_required"
    case .sessionUnavailable: "session_unavailable"
    case .sessionUnknown: "session_unknown"
    case .sessionCapacity: "session_capacity"
    case .sessionNotAllowed: "session_not_allowed"
    case .transportNotAllowed: "transport_not_allowed"
    case .relayNotAllowed: "relay_not_allowed"
    case .rateLimited: "rate_limited"
    case .handshake(let rejection): rejection.reason
    case .frame(let rejection): rejection.answered
    case .responseTooLarge: "response_too_large"
    case .bodyTooLarge: "body_too_large"
    case .bodyUnreadable: "body_unreadable"
    case .unsupportedMediaType: "unsupported_media_type"
    case .unrepresentable: "internal_error"
    case .clockRefused(let reason): reason
    case .gatewaySignIn(let rejection): rejection.reason
    case .responderUnavailable: "responder_unavailable"
    case .routed(let problem): problem.reason
    }
  }

  /// The status codes of the spec's description.
  var status: Int {
    switch self {
    case .refusedWithRosters(let rejection, _, _, _): APIProblem.queue(rejection).status
    case .queue(.clockReset(let rejection)): Self.status(of: rejection)
    case .clockResetRefused(.storeUnavailable): 503
    case .clockResetRefused: 409
    case .queue(.object(let rejection)): Self.status(of: rejection)
    case .queue(.roster(let rejection)): Self.status(of: rejection)
    case .queue(.checkpoint(let rejection)): Self.status(of: rejection)
    case .queue(.relayAdmission(let rejection)): Self.status(of: rejection)
    case .queue(.prekey(let rejection)): Self.status(of: rejection)
    case .queue(.enrollmentPrekey(let rejection)): Self.status(of: rejection)
    case .queue(.body), .queue(.invalidBody), .queue(.sealedPayload), .queue(.pathBodyMismatch),
      .queue(.bandNotAllowed),
      .queue(.invalidQuery), .queue(.settingNotTunable), .queue(.tuningOutOfBounds), .queue(.invalidTuning),
      .queue(.enrollmentRequest), .bodyUnreadable, .sessionNotAllowed, .transportNotAllowed, .frame:
      400
    case .handshake(let rejection): Self.status(of: rejection)
    case .gatewaySignIn(let rejection): Self.status(of: rejection)
    case .sessionRequired, .sessionUnknown: 401
    case .queue(.wrongIdentityKind), .queue(.notOwn), .queue(.permissionDenied),
      .queue(.signersNotAuthorized),
      .queue(.tokenNotOpen), .queue(.clockOffsetExceeded), .relayNotAllowed:
      403
    case .queue(.notFound): 404
    case .queue(.conflictingResubmission), .queue(.alreadyTerminal), .queue(.staleAttempt),
      .queue(.offerExpired),
      .queue(.jobExpired), .queue(.outcomeNotAllowed), .queue(.heartbeatRequired), .queue(.staleHeartbeat),
      .queue(.signedBeforeReset), .queue(.resetPredatesCoordinatorReset), .queue(.staleReport),
      .queue(.overCapacity), .queue(.rosterCapExceeded), .queue(.tuningChainBroken), .queue(.rosterChanged),
      .queue(.rosterOutOfOrder), .queue(.tokenUsed):
      409
    case .bodyTooLarge: 413
    case .unsupportedMediaType: 415
    case .queue(.quotaExceeded), .queue(.rateLimited), .rateLimited: 429
    case .queue(.rosterUnavailable), .queue(.storeUnavailable), .queue(.verificationBusy),
      .sessionUnavailable,
      .sessionCapacity, .clockRefused, .responderUnavailable:
      503
    case .unrepresentable, .responseTooLarge: 500
    case .routed(let problem): problem.status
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

  /// As the same reasons are answered elsewhere: the signed object's own; the body 400, or 413 over its size; who
  /// signed it 403.
  private static func status(of rejection: GatewaySignInRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .bodyTooLarge: 413
    case .body, .invalidBody: 400
    case .signersNotAuthorized, .wrongIdentityKind, .vaultNodeServes, .permissionDenied: 403
    }
  }

  /// Structure and body 400, the signers and anchor 403, the chain 409 (docs/spec/roster.md).
  private static func status(of rejection: RosterRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .signersNotAuthorized, .trustModeMismatch, .genesisNotAnchored, .anchorMismatch, .anchorNotActive:
      403
    case .notBasedOnCurrentRoster, .epochRegressed, .versionNotIncreasing, .chainBroken,
      .issuedBeforePredecessor:
      409
    case .malformedBody, .duplicateMemberName, .nonASCIIMemberName, .nonIntegerNumber, .unknownField,
      .integerOutOfRange, .headerMismatch, .invalidGenesis, .unsupportedMinimumSuite, .invalidEngineVersion,
      .engineTooOld, .invalidName, .duplicateName, .reservedName,
      .unknownRole, .unknownTier, .invalidPattern, .emptyScopeList, .invalidScope, .scopeNotAllowed,
      .conditionNotAllowed, .invalidBuiltinRole, .malformedKey, .duplicateKey, .invalidVaultNode,
      .consoleOnlyPermissionBoundRemotely, .nodeOnlyPermissionBoundToNonNode,
      .deviceOnlyPermissionBoundToNonDevice, .routeAndServeShared, .vaultNodeServes, .missingCapacityCaps,
      .invalidCapacityCaps, .invalidSchedulingBounds, .invalidRelay, .invalidRelayUse,
      .noActiveVaultNode, .noActiveConsole:
      400
    }
  }

  /// As a device's check of the same prekey would refuse it: the key 401, the signers 403, the body 400.
  private static func status(of rejection: AuthorityRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .authorityKeyMismatch: 401
    case .signersNotAuthorized: 403
    case .body, .invalidPublicKey, .invalidConsole: 400
    }
  }

  private static func status(of rejection: PrekeyRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .body, .invalidPublicKey: 400
    case .signersNotAuthorized: 403
    }
  }

  private static func status(of rejection: ClockResetRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .body, .invalidBody: 400
    case .trustModeMismatch, .signersNotAuthorized: 403
    }
  }

  private static func status(of rejection: RosterCheckpointRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .body, .invalidRosterHash: 400
    case .trustModeMismatch, .signersNotAuthorized: 403
    case .rosterNotCurrent, .rosterMismatch: 409
    }
  }

  /// As docs/spec/relay.md, "Admission", gives them: the body 400; the trust mode and the signers 403; the roster,
  /// the list and the record held 409. A request over its size limit is refused 413 before any of these.
  private static func status(of rejection: RelayAdmissionRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .trustModeMismatch, .signersNotAuthorized: 403
    case .body, .bodyTooLarge, .tooManyIdentities, .invalidName, .duplicateName, .identitiesNotSorted,
      .malformedKey, .invalidRelayUse:
      400
    case .noRelay, .rosterNotCurrent, .rosterMismatch, .admissionMismatch, .admissionConflict,
      .staleAdmission:
      409
    }
  }

  private static func status(of rejection: SignedObjectRejection) -> Int {
    switch rejection {
    case .malformed, .unsupportedProtocolVersion, .protocolVersionBelowFloor, .signerListMismatch,
      .unknownSuite,
      .suiteBelowFloor, .unexpectedObjectType, .bodyDigestMismatch, .lifetimeTooLong, .notYetValid, .expired:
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

  init(_ refusal: SessionRefusal) {
    switch refusal {
    case .rosterUnavailable: self = .queue(.rosterUnavailable)
    case .capacity: self = .sessionCapacity
    case .handshake(let rejection): self = .handshake(rejection)
    case .unknown: self = .sessionUnknown
    case .frame(let rejection): self = .frame(rejection)
    case .rateLimited(let seconds): self = .rateLimited(retryAfterSeconds: seconds)
    case .verificationBusy: self = .queue(.verificationBusy)
    case .relayNotAllowed: self = .relayNotAllowed
    case .responderUnavailable: self = .responderUnavailable
    }
  }

  /// Seconds the client waits before sending again: for a 503, and for a request over its identity's budget. A check
  /// refused as too many run is over within moments, so it is sent again soonest.
  private var retryAfterSeconds: Int64? {
    switch self {
    case .rateLimited(let seconds), .queue(.rateLimited(let seconds)): seconds
    case .queue(.verificationBusy): 1
    default: status == 503 ? Self.retryAfter : nil
    }
  }

  var response: Components.Responses.Problem {
    var body = Components.Schemas.Problem(reason: reason)
    switch self {
    case .queue(let rejection):
      body.detail = rejection.detail
      if case .clockOffsetExceeded(let figures) = rejection {
        body.clock_offset_milliseconds = figures.offsetMilliseconds
        body.clock_offset_bound_milliseconds = figures.boundMilliseconds
      }
    case .refusedWithRosters(let rejection, let delivery, let clockReset, let clock):
      body.detail = rejection.detail
      body.rosters = delivery.rosters.map(Base64EncodedData.init)
      body.roster_version = Int64(clamping: delivery.rosterVersion)
      body.roster_checkpoint = delivery.checkpoint.map(Base64EncodedData.init)
      body.clock_reset = clockReset.map(Base64EncodedData.init)
      body.clock = clock.map(Components.Schemas.ExchangeTimes.init)
    case .routed(let problem):
      body.detail = problem.detail
    default:
      break
    }
    return Components.Responses.Problem(
      headers: .init(Retry_hyphen_After: retryAfterSeconds), body: .json(body))
  }
}

/// A routed session's responder's refusal, as its link carried it: passed back only when it is a well-formed Problem, a
/// status from 400 to 599 and a JSON body whose `reason` is a token (docs/spec/session.md, "Routed sessions"). Only its
/// `reason` and `detail` are passed back: every other member of a Problem is a statement of the coordinator's own, its
/// rosters or its clock, which no responder makes for it. Its `Retry-After` is the coordinator's for its status, as
/// the link carries no header.
struct RoutedProblem: Equatable, Sendable {
  let status: Int
  let reason: String
  let detail: String?

  /// The Problem `reply` holds; nil when it is not a well-formed one.
  init?(_ reply: LinkReply) {
    guard (400...599).contains(reply.status),
      let problem = try? JSONDecoder().decode(Components.Schemas.Problem.self, from: reply.body),
      Token.isValid(problem.reason)
    else { return nil }
    status = Int(reply.status)
    reason = problem.reason
    detail = problem.detail
  }
}
