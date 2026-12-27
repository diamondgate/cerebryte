import CerebryteEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage

/// Why the queue refused a request. ``reason`` is stable: clients act on it and it labels metrics.
public enum QueueRejection: Error, Equatable, Sendable {
  /// The signed object failed verification; the signed-object reason is used as is.
  case object(SignedObjectRejection)
  /// The body is not strict I-JSON for its type.
  case body(StrictJSONBodyError)
  /// The body parsed but a value is out of range or not a token.
  case invalidBody(String)
  /// A job id or attempt number in the path differs from the signed body's.
  case pathBodyMismatch
  /// `urgent` (class-assigned only), or a band above `batch` from an agent.
  case bandNotAllowed
  /// The submitter has its maximum of queued jobs.
  case quotaExceeded
  /// The signer's identity kind may not make this request.
  case wrongIdentityKind
  /// The roster grants the requester no permission for this request; the reason is the evaluator's.
  case permissionDenied(AuthorizationDenial)
  /// The node's live attempts, this one among them, exceed the capacity the node itself last reported.
  case overCapacity
  /// The node's live attempts, this one among them, fit what the node reported but exceed its roster caps.
  case rosterCapExceeded
  /// The attempt is assigned to another node.
  case notOwn
  /// No such job or attempt, or another submitter's job.
  case notFound
  /// The same signer and unique id were submitted with different content.
  case conflictingResubmission
  case alreadyTerminal
  /// The attempt is no longer live: lost, abandoned, canceled or ended.
  case staleAttempt
  case offerExpired
  case jobExpired
  /// The reported outcome does not fit the attempt: `refused` after start, or anything else before it.
  case outcomeNotAllowed
  /// The node has no accepted heartbeat, or is suspect or lost.
  case heartbeatRequired
  /// The node's clock standing is `refused`: by the coordinator's reading, its clock is beyond the refuse limit, or
  /// cannot be told within it (docs/spec/time.md, "Limits").
  case clockOffsetExceeded(ClockOffsetFigures)
  /// The heartbeat is older than the node's last accepted one.
  case staleHeartbeat
  /// A claim or heartbeat signed no later than the latest the coordinator took from its node before a reset of its
  /// clock mark: its replay record may have been pruned while the clock ran ahead, so it may be a copy.
  case signedBeforeReset
  /// A reset of another node, signed before the coordinator's latest reset was applied, published while that node's
  /// floor is ahead of the coordinator's time: the node's heartbeats naming it would stay below the floor, and once
  /// it applied the reset it would take no other.
  case resetPredatesCoordinatorReset
  /// A metrics report of the held one's run, no later than it by sequence.
  case staleReport
  /// The coordinator has no roster yet, so it cannot check signers.
  case rosterUnavailable
  case storeUnavailable
  /// A list query's limit or cursor is invalid.
  case invalidQuery(String)
  /// The tuning sets a setting the roster gives no bounds; the setting's name.
  case settingNotTunable(String)
  /// The tuning sets a value outside the roster's bounds or the engine's safety range; the setting's name.
  case tuningOutOfBounds(String)
  /// The tuned values contradict each other.
  case invalidTuning(String)
  /// The tuning does not name the current tuning's content hash as the one it replaces.
  case tuningChainBroken
  /// A roster was adopted between checking the request, under roster version `checked`, and applying it under
  /// `current`. Nothing was recorded: sending the same bytes again checks them under the current roster.
  case rosterChanged(checked: UInt64, current: UInt64)
  /// A published roster was refused; the roster reason is used as is.
  case roster(RosterRejection)
  /// A published roster whose signatures verified is not based on the current roster
  /// (`not_based_on_current_roster`): based on a newer one, the versions between are missing; on an older one,
  /// it must be signed again as the current roster's successor. Refused before its signatures verified, it is
  /// ``roster(_:)``, whose detail names no version.
  case rosterOutOfOrder(basedOn: UInt64, current: UInt64)
  /// A published roster checkpoint was refused; the checkpoint reason is used as is.
  case checkpoint(RosterCheckpointRejection)
  /// A published `relay-admission` was refused; the relay admission reason is used as is.
  case relayAdmission(RelayAdmissionRejection)
  /// A published prekey was refused for a prekey's own rules; the prekey reason is used as is.
  case prekey(PrekeyRejection)
  /// A published `clock-reset` was refused; the reset reason is used as is.
  case clockReset(ClockResetRejection)
  /// A job spec's payload is not a sealed box whose header the coordinator can read; the reason is the box's.
  case sealedPayload(PayloadSealRejection)
  /// An object only the enrollment authority signs is not signed by one identity key alone, of a vault node of the
  /// current roster or, under development trust, the development key.
  case signersNotAuthorized
  /// A published `enrollment-prekey` fails a check a device applies; the device's reason is used as is.
  case enrollmentPrekey(AuthorityRejection)
  /// An enrollment envelope does not parse; the request reason is used as is.
  case enrollmentRequest(EnrollmentRequestRejection)
  /// No request slot is open for the enrollment envelope's token id: never announced, or expired.
  case tokenNotOpen
  /// The token's slot already took another request.
  case tokenUsed
  /// The signer of a request outside a session is over its request budget, for the seconds given. Nothing was
  /// recorded, so the same bytes may be sent again once they pass.
  case rateLimited(retryAfterSeconds: Int64)
  /// As many checks of signatures nothing has authenticated run as the coordinator allows. Nothing was checked or
  /// recorded, so the same bytes may be sent again.
  case verificationBusy

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .body(let error): error.rawValue
    case .invalidBody: "invalid_body"
    case .pathBodyMismatch: "path_body_mismatch"
    case .bandNotAllowed: "band_not_allowed"
    case .quotaExceeded: "quota_exceeded"
    case .wrongIdentityKind: "wrong_identity_kind"
    case .permissionDenied(let denial): denial.rawValue
    case .overCapacity: "over_capacity"
    case .rosterCapExceeded: "roster_cap_exceeded"
    case .notOwn: "not_own"
    case .notFound: "not_found"
    case .conflictingResubmission: "conflicting_resubmission"
    case .alreadyTerminal: "already_terminal"
    case .staleAttempt: "stale_attempt"
    case .offerExpired: "offer_expired"
    case .jobExpired: "job_expired"
    case .outcomeNotAllowed: "outcome_not_allowed"
    case .heartbeatRequired: "heartbeat_required"
    case .clockOffsetExceeded: "clock_offset_exceeded"
    case .staleHeartbeat: "stale_heartbeat"
    case .signedBeforeReset: "signed_before_reset"
    case .resetPredatesCoordinatorReset: "reset_predates_coordinator_reset"
    case .staleReport: "stale_report"
    case .rosterUnavailable: "roster_unavailable"
    case .storeUnavailable: "store_unavailable"
    case .invalidQuery: "invalid_query"
    case .settingNotTunable: "setting_not_tunable"
    case .tuningOutOfBounds: "tuning_out_of_bounds"
    case .invalidTuning: "invalid_tuning"
    case .tuningChainBroken: "tuning_chain_broken"
    case .rosterChanged: "roster_changed"
    case .roster(let rejection): rejection.reason
    case .rosterOutOfOrder: RosterRejection.notBasedOnCurrentRoster.reason
    case .checkpoint(let rejection): rejection.reason
    case .relayAdmission(let rejection): rejection.reason
    case .prekey(let rejection): rejection.reason
    case .clockReset(let rejection): rejection.reason
    case .sealedPayload(let rejection): rejection.reason
    case .signersNotAuthorized: "signers_not_authorized"
    case .enrollmentPrekey(let rejection): rejection.reason
    case .enrollmentRequest(let rejection): rejection.reason
    case .tokenNotOpen: "token_not_open"
    case .tokenUsed: "token_used"
    case .rateLimited: "rate_limited"
    case .verificationBusy: "verification_busy"
    }
  }

  /// A job object's body rule, under the same reason.
  init(_ error: JobBodyError) {
    switch error {
    case .invalidBody(let detail): self = .invalidBody(detail)
    case .bandNotAllowed: self = .bandNotAllowed
    }
  }

  public var detail: String? {
    switch self {
    case .invalidBody(let detail), .invalidQuery(let detail), .settingNotTunable(let detail),
      .tuningOutOfBounds(let detail), .invalidTuning(let detail):
      detail
    case .roster(.notBasedOnCurrentRoster):
      "Not based on the current roster: publish the rosters it follows first, or sign it again as the "
        + "current roster's successor."
    case .roster(let rejection):
      rejection.detail
    case .rosterOutOfOrder(let basedOn, let current) where basedOn > current:
      "ahead: based on roster version \(basedOn); the coordinator holds version \(current). Publish the versions "
        + "after \(current) first."
    case .rosterOutOfOrder(let basedOn, let current):
      "behind: based on roster version \(basedOn); the coordinator holds version \(current). Sign it again as "
        + "the successor of version \(current)."
    case .rosterChanged(let checked, let current):
      "checked under roster version \(checked); the coordinator holds version \(current). Send it again."
    case .clockOffsetExceeded(let figures):
      "This node's clock is beyond the coordinator's refuse limit of \(figures.refuseMilliseconds) ms either way, "
        + "or cannot be told within it: it gets no new work until it is back within it."
    default: nil
    }
  }
}

/// Why the queue could not start on its stored roster.
public enum RosterStartError: Error, Equatable, Sendable {
  /// The stored chain could not be read or failed re-verification.
  case load(RosterLoadError)
  /// The stored roster `version` loaded, but computing the policy under it or dropping the queued jobs of
  /// submitters it has suspended failed.
  case apply(version: UInt64, QueueRejection)
}
