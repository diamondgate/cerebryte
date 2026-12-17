import CerebryteAPI
import CerebryteProtocol
import CerebryteQueue

/// Why the API refused a request: the queue's reasons, plus what only the HTTP layer can tell.
enum APIProblem: Error {
  case queue(QueueRejection)
  /// A read with no session-authenticated peer.
  case sessionRequired
  case bodyTooLarge
  case bodyUnreadable
  case unsupportedMediaType
  /// The queue returned a value the spec cannot express: a build defect.
  case unrepresentable

  /// Seconds a client waits before retrying a 503.
  static let retryAfter: Int64 = 5

  var reason: String {
    switch self {
    case .queue(let rejection): rejection.reason
    case .sessionRequired: "session_required"
    case .bodyTooLarge: "body_too_large"
    case .bodyUnreadable: "body_unreadable"
    case .unsupportedMediaType: "unsupported_media_type"
    case .unrepresentable: "internal_error"
    }
  }

  /// The status codes of the spec's description.
  var status: Int {
    switch self {
    case .queue(.object(let rejection)): Self.status(of: rejection)
    case .queue(.roster(let rejection)): Self.status(of: rejection)
    case .queue(.checkpoint(let rejection)): Self.status(of: rejection)
    case .queue(.body), .queue(.invalidBody), .queue(.pathBodyMismatch), .queue(.bandNotAllowed),
      .queue(.invalidQuery), .queue(.settingNotTunable), .queue(.tuningOutOfBounds), .queue(.invalidTuning),
      .bodyUnreadable:
      400
    case .sessionRequired: 401
    case .queue(.wrongIdentityKind), .queue(.notOwn), .queue(.permissionDenied): 403
    case .queue(.notFound): 404
    case .queue(.conflictingResubmission), .queue(.alreadyTerminal), .queue(.staleAttempt),
      .queue(.offerExpired),
      .queue(.jobExpired), .queue(.outcomeNotAllowed), .queue(.heartbeatRequired), .queue(.staleHeartbeat),
      .queue(.overCapacity), .queue(.rosterCapExceeded), .queue(.tuningChainBroken), .queue(.rosterChanged):
      409
    case .bodyTooLarge: 413
    case .unsupportedMediaType: 415
    case .queue(.quotaExceeded): 429
    case .queue(.rosterUnavailable), .queue(.storeUnavailable): 503
    case .unrepresentable: 500
    }
  }

  /// Structure and body 400, the signers and anchor 403, the chain 409 (docs/spec/roster.md).
  private static func status(of rejection: RosterRejection) -> Int {
    switch rejection {
    case .object(let rejection): status(of: rejection)
    case .signersNotAuthorized, .trustModeMismatch, .genesisNotAnchored, .anchorMismatch, .anchorNotActive:
      403
    case .notBasedOnCurrentRoster, .epochRegressed, .versionNotIncreasing, .chainBroken: 409
    case .malformedBody, .duplicateMemberName, .nonASCIIMemberName, .nonIntegerNumber, .unknownField,
      .integerOutOfRange, .headerMismatch, .invalidGenesis, .unsupportedMinimumSuite, .invalidName,
      .duplicateName,
      .unknownRole, .unknownTier, .invalidPattern, .emptyScopeList, .invalidScope, .scopeNotAllowed,
      .conditionNotAllowed, .invalidBuiltinRole, .malformedKey, .duplicateKey, .invalidVaultNode,
      .consoleOnlyPermissionBoundRemotely, .nodeOnlyPermissionBoundToNonNode, .missingCapacityCaps,
      .invalidCapacityCaps, .invalidSchedulingBounds, .noActiveVaultNode, .noActiveConsole:
      400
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

  var response: Components.Responses.Problem {
    let detail: String? = if case .queue(let rejection) = self { rejection.detail } else { nil }
    return Components.Responses.Problem(
      headers: .init(Retry_hyphen_After: status == 503 ? Self.retryAfter : nil),
      body: .json(.init(reason: reason, detail: detail)))
  }
}
