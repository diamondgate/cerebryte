import CerebryteCore

/// The values of one label, from a compiled enum. A label value is never built from a string a request carries:
/// a value that is not a case of its enum cannot be made.
public protocol MetricLabelEnum: RawRepresentable, CaseIterable, Sendable where RawValue == String {}

/// A reason a request, object or frame was refused, drawn from the stable reasons the engine's verifiers and
/// the queue already use. Anything else counts as `other`; `none` is for a decision that carries no reason.
public enum Reason: String, MetricLabelEnum {
  case none
  case other
  case malformedFrame = "malformed_frame"
  case wrongSession = "wrong_session"
  case unexpectedFrameType = "unexpected_frame_type"
  case counterOutOfOrder = "counter_out_of_order"
  case frameUnsealFailed = "frame_unseal_failed"
  case invalidPadding = "invalid_padding"
  case invalidMessage = "invalid_message"
  case malformedBody = "malformed_body"
  case duplicateMemberName = "duplicate_member_name"
  case nonAsciiMemberName = "non_ascii_member_name"
  case nonIntegerNumber = "non_integer_number"
  case unknownField = "unknown_field"
  case evidenceRosterMismatch = "evidence_roster_mismatch"
  case conditionNotSupported = "condition_not_supported"
  case unknownTier = "unknown_tier"
  case unknownSubject = "unknown_subject"
  case subjectNotActive = "subject_not_active"
  case permissionNotGranted = "permission_not_granted"
  case bindingExpired = "binding_expired"
  case outOfScope = "out_of_scope"
  case templateRequired = "template_required"
  case presenceRequired = "presence_required"
  case presenceKeyNotHardware = "presence_key_not_hardware"
  case vaultApprovalRequired = "vault_approval_required"
  case consoleRequired = "console_required"
  case malformed
  case unsupportedProtocolVersion = "unsupported_protocol_version"
  case protocolVersionBelowFloor = "protocol_version_below_floor"
  case signerListMismatch = "signer_list_mismatch"
  case unknownSuite = "unknown_suite"
  case suiteBelowFloor = "suite_below_floor"
  case unexpectedObjectType = "unexpected_object_type"
  case presenceSignerMismatch = "presence_signer_mismatch"
  case unsupportedSignerReference = "unsupported_signer_reference"
  case developmentSignerNotAccepted = "development_signer_not_accepted"
  case unknownSigner = "unknown_signer"
  case invalidSignature = "invalid_signature"
  case bodyDigestMismatch = "body_digest_mismatch"
  case wrongFleet = "wrong_fleet"
  case wrongAudience = "wrong_audience"
  case staleEpoch = "stale_epoch"
  case lifetimeTooLong = "lifetime_too_long"
  case notYetValid = "not_yet_valid"
  case expired
  case replayed
  case replayStoreUnavailable = "replay_store_unavailable"
  case notRecorded = "not_recorded"
  case rosterStale = "roster_stale"
  case signerNotActive = "signer_not_active"
  case signerExpired = "signer_expired"
  case checkedByAnotherVerifier = "checked_by_another_verifier"
  case invalidSealedPayload = "invalid_sealed_payload"
  case payloadNotForThisNode = "payload_not_for_this_node"
  case prekeyNotHeld = "prekey_not_held"
  case payloadUnsealFailed = "payload_unseal_failed"
  case invalidPayload = "invalid_payload"
  case noRecipients = "no_recipients"
  case tooManyRecipients = "too_many_recipients"
  case duplicateRecipient = "duplicate_recipient"
  case payloadTooLarge = "payload_too_large"
  case invalidBinding = "invalid_binding"
  case sealingFailed = "sealing_failed"
  case invalidBody = "invalid_body"
  case pathBodyMismatch = "path_body_mismatch"
  case bandNotAllowed = "band_not_allowed"
  case quotaExceeded = "quota_exceeded"
  case wrongIdentityKind = "wrong_identity_kind"
  case overCapacity = "over_capacity"
  case rosterCapExceeded = "roster_cap_exceeded"
  case notOwn = "not_own"
  case notFound = "not_found"
  case conflictingResubmission = "conflicting_resubmission"
  case alreadyTerminal = "already_terminal"
  case staleAttempt = "stale_attempt"
  case offerExpired = "offer_expired"
  case jobExpired = "job_expired"
  case outcomeNotAllowed = "outcome_not_allowed"
  case heartbeatRequired = "heartbeat_required"
  case clockOffsetExceeded = "clock_offset_exceeded"
  case staleHeartbeat = "stale_heartbeat"
  case signedBeforeReset = "signed_before_reset"
  case resetPredatesCoordinatorReset = "reset_predates_coordinator_reset"
  case rosterUnavailable = "roster_unavailable"
  case storeUnavailable = "store_unavailable"
  case invalidQuery = "invalid_query"
  case settingNotTunable = "setting_not_tunable"
  case tuningOutOfBounds = "tuning_out_of_bounds"
  case invalidTuning = "invalid_tuning"
  case tuningChainBroken = "tuning_chain_broken"
  case rosterChanged = "roster_changed"
  case signersNotAuthorized = "signers_not_authorized"
  case tokenNotOpen = "token_not_open"
  case tokenUsed = "token_used"
  case rateLimited = "rate_limited"
  case verificationBusy = "verification_busy"
  case invalidScope = "invalid_scope"
  case issuedBeforePredecessor = "issued_before_predecessor"
  case duplicateKey = "duplicate_key"
  case versionNotIncreasing = "version_not_increasing"
  case unknownRole = "unknown_role"
  case trustModeMismatch = "trust_mode_mismatch"
  case invalidGenesis = "invalid_genesis"
  case chainBroken = "chain_broken"
  case invalidPattern = "invalid_pattern"
  case invalidName = "invalid_name"
  case noActiveConsole = "no_active_console"
  case missingCapacityCaps = "missing_capacity_caps"
  case invalidVaultNode = "invalid_vault_node"
  case genesisNotAnchored = "genesis_not_anchored"
  case invalidBuiltinRole = "invalid_builtin_role"
  case anchorNotActive = "anchor_not_active"
  case unsupportedMinimumSuite = "unsupported_minimum_suite"
  case epochRegressed = "epoch_regressed"
  case notBasedOnCurrentRoster = "not_based_on_current_roster"
  case headerMismatch = "header_mismatch"
  case scopeNotAllowed = "scope_not_allowed"
  case invalidCapacityCaps = "invalid_capacity_caps"
  case integerOutOfRange = "integer_out_of_range"
  case conditionNotAllowed = "condition_not_allowed"
  case anchorMismatch = "anchor_mismatch"
  case nodeOnlyPermissionBoundToNonNode = "node_only_permission_bound_to_non_node"
  case deviceOnlyPermissionBoundToNonDevice = "device_only_permission_bound_to_non_device"
  case routeAndServeShared = "route_and_serve_shared"
  case vaultNodeServes = "vault_node_serves"
  case consoleOnlyPermissionBoundRemotely = "console_only_permission_bound_remotely"
  case noActiveVaultNode = "no_active_vault_node"
  case emptyScopeList = "empty_scope_list"
  case malformedKey = "malformed_key"
  case invalidSchedulingBounds = "invalid_scheduling_bounds"
  case invalidRelay = "invalid_relay"
  case invalidRelayUse = "invalid_relay_use"
  case invalidEngineVersion = "invalid_engine_version"
  case engineTooOld = "engine_too_old"
  case duplicateName = "duplicate_name"
  case reservedName = "reserved_name"
  case rosterNotCurrent = "roster_not_current"
  case rosterMismatch = "roster_mismatch"
  // A relay admission's own refusals (CerebryteProtocol's `RelayAdmissionRejection`), and a stored one whose columns
  // say other than its bytes.
  case noRelay = "no_relay"
  case bodyTooLarge = "body_too_large"
  case tooManyIdentities = "too_many_identities"
  case identitiesNotSorted = "identities_not_sorted"
  case admissionMismatch = "admission_mismatch"
  case admissionConflict = "admission_conflict"
  case staleAdmission = "stale_admission"
  case storedColumnsDisagree = "stored_columns_disagree"
  // A model gateway's refusals of a start's model request (CerebryteProtocol's `ModelRequestRejection`).
  case requestDigestMismatch = "request_digest_mismatch"
  case signerNotPeer = "signer_not_peer"
  case maxCostExceeded = "max_cost_exceeded"
  case invalidRosterHash = "invalid_roster_hash"
  case invalidConsole = "invalid_console"
  case authorityKeyMismatch = "authority_key_mismatch"
  case payloadNotSealed = "payload_not_sealed"
  case invalidKey = "invalid_key"
  case tokenMismatch = "token_mismatch"
  case requestMismatch = "request_mismatch"
  case invalidRequest = "invalid_request"
  case grantMismatch = "grant_mismatch"
  case invalidProof = "invalid_proof"
  case initiatorMismatch = "initiator_mismatch"
  case invalidEncapsulation = "invalid_encapsulation"
  case invalidPublicKey = "invalid_public_key"
  case keyGenerationFailed = "key_generation_failed"
  case pendingEnded = "pending_ended"
  case responderMismatch = "responder_mismatch"
  case responderNotRouting = "responder_not_routing"
  case responderNotServing = "responder_not_serving"
  case signingFailed = "signing_failed"
  case suiteMismatch = "suite_mismatch"
  case transcriptMismatch = "transcript_mismatch"
  case sessionUnknown = "session_unknown"
  case relayNotAllowed = "relay_not_allowed"
  case startedWithoutAcknowledgment = "started_without_acknowledgment"
  case fencedNotAssignedToNode = "fenced_not_assigned_to_node"
  // The worker's own refusals of an offer or a cancel (CerebryteJobs' `WorkerRefusal` and `CancelRefusal`, and the
  // worker's checks 7 and 8).
  case offerMismatch = "offer_mismatch"
  case staleOffer = "stale_offer"
  case labelsNotMatched = "labels_not_matched"
  case unsupportedTask = "unsupported_task"
  case leasesUnavailable = "leases_unavailable"
  case jobMismatch = "job_mismatch"
  case insufficientCapacity = "insufficient_capacity"
  case rosterStaleForWork = "roster_stale_for_work"
  /// No answer came back: a transport error or a timeout.
  case unreachable
  case staleReport = "stale_report"
  // A node's refusals of a clock reset (CerebryteStorage's `ClockResetRefusal`).
  case otherNode = "other_node"
  case quarantinePending = "quarantine_pending"
  case markMismatch = "mark_mismatch"
  case clockDisagrees = "clock_disagrees"
  case notBehind = "not_behind"
  case clockSetBack = "clock_set_back"
  case alreadyApplied = "already_applied"
  /// A routed hello's or frame's responder holds the permission but no link to the coordinator, or one with no room.
  case responderUnavailable = "responder_unavailable"
  // The coordinator's clock refuses new work (CerebryteStorage's `ClockState`), as it refuses a gateway's sign-in.
  case clockBehind = "clock_behind"
  case clockUnconfirmed = "clock_unconfirmed"
  case clockQuarantined = "clock_quarantined"
}

extension Reason {
  /// The label of a stable reason token, or `other` for one this enum does not list.
  public init(token: String) { self = Reason(rawValue: token) ?? .other }
}

/// Why a job changed state or an attempt was acted on (the queue's `TransitionReason`).
public enum TransitionReasonLabel: String, MetricLabelEnum {
  case submitted
  case submittedUnderDevelopmentKey = "submitted_under_development_key"
  case offered, started
  case startedByHeartbeat = "started_by_heartbeat"
  case specExpired = "spec_expired"
  case canceledBySubmitter = "canceled_by_submitter"
  case cancelRequested = "cancel_requested"
  case canceledByWorker = "canceled_by_worker"
  case submitterNotActive = "submitter_not_active"
  case offerTimedOut = "offer_timed_out"
  case nodeSuspect = "node_suspect"
  case startNotPermitted = "start_not_permitted"
  case clockRefused = "clock_refused"
  case clockOffset = "clock_offset"
  case overCapacity = "over_capacity"
  case refusedByWorker = "refused_by_worker"
  case succeeded
  case jobFailed = "job_failed"
  case infrastructureFailure = "infrastructure_failure"
  case nodeLost = "node_lost"
  case retriesExhausted = "retries_exhausted"
  case expiredBeforeRetry = "expired_before_retry"
  case runtimeExceeded = "runtime_exceeded"
  case startedWithoutAcknowledgment = "started_without_acknowledgment"
  case lateResult = "late_result"
  case lateRefusal = "late_refusal"
  case fencedSuperseded = "fenced_superseded"
  case fencedNotAssignedToNode = "fenced_not_assigned_to_node"
  case other
}

/// A job's state.
public enum JobStateLabel: String, MetricLabelEnum {
  case queued, assigned, running
  case cancelRequested = "cancel_requested"
  case succeeded, failed, canceled, expired
  case outcomeUnknown = "outcome_unknown"
}

/// The states a job holds while it is not finished.
public enum OpenJobState: String, MetricLabelEnum {
  case queued, assigned, running
  case cancelRequested = "cancel_requested"
  case outcomeUnknown = "outcome_unknown"
}

/// A priority band.
public enum BandLabel: String, MetricLabelEnum {
  case urgent, interactive, ci, batch, background
}

/// A node's liveness as the coordinator judges it.
public enum LivenessLabel: String, MetricLabelEnum {
  case alive, suspect, lost
}

/// Which process checked a request or an object.
public enum VerifierLabel: String, MetricLabelEnum {
  case coordinator, worker, gateway
}

/// Where a roster or checkpoint came from.
public enum RosterSourceLabel: String, MetricLabelEnum {
  case load, publish, heartbeat, directory
}

/// A signed object's type; `none` for a request that is not a signed object, such as a read.
public enum ObjectTypeLabel: String, MetricLabelEnum {
  /// A request that is not a signed object, such as a policy read.
  case none
  /// A signed object type this list does not name.
  case other
  case attemptResult = "attempt-result"
  case attemptStart = "attempt-start"
  case directoryRequest = "directory-request"
  case enrollmentPending = "enrollment-pending"
  case enrollmentPrekey = "enrollment-prekey"
  case enrollmentResponse = "enrollment-response"
  case enrollmentToken = "enrollment-token"
  case gatewaySignIn = "gateway-sign-in"
  case heartbeat
  case jobCancel = "job-cancel"
  case jobClaim = "job-claim"
  case jobSpec = "job-spec"
  case modelRequest = "model-request"
  case clockReset = "clock-reset"
  case nodeMetrics = "node-metrics"
  case prekey
  case relayAdmission = "relay-admission"
  case roster
  case rosterCheckpoint = "roster-checkpoint"
  case schedulingTuning = "scheduling-tuning"
  case sessionAccept = "session-accept"
  case sessionFinish = "session-finish"
  case sessionHello = "session-hello"
}

/// A control API operation, by its operation id.
public enum OperationLabel: String, MetricLabelEnum {
  case getHealth, submitJob, listJobs, getJob, cancelJob, claimJob, startAttempt, reportAttemptResult
  case reportHeartbeat, reportNodeMetrics, getSchedulingTuning, setSchedulingTuning, readDirectory,
    publishRoster
  case publishRosterCheckpoint, publishPrekey, getEnrollmentAuthority, publishEnrollmentPrekey
  case openEnrollmentToken, submitEnrollmentRequest, listPendingEnrollmentRequests
  case storeEnrollmentResponse, getEnrollmentResponse, getSessionResponder, openSession
  case exchangeSessionFrame, getMetrics, getMetricsText, getNodeMetricsReport, publishClockReset
  case publishRelayAdmission
}

/// One of the queue's sealing checks.
public enum SealingCheckLabel: String, MetricLabelEnum {
  case dropPrekeys = "drop_prekeys"
  case nodesWithoutPrekey = "nodes_without_prekey"
  case jobsWithoutRecipient = "jobs_without_recipient"
}

/// A permission of the compiled catalog.
public enum PermissionLabel: String, MetricLabelEnum {
  case jobsSubmit = "jobs.submit"
  case jobsStatusRead = "jobs.status.read"
  case jobsCancel = "jobs.cancel"
  case nodeJobsRun = "node.jobs.run"
  case nodeHeartbeat = "node.heartbeat"
  case nodeResultsReport = "node.results.report"
  case nodeRoute = "node.route"
  case scheduleTuningWrite = "schedule.tuning.write"
  case policyRead = "policy.read"
  case rosterRead = "roster.read"
  case metricsRead = "metrics.read"
  case modelInvoke = "model.invoke"
  case nodeModelServe = "node.model.serve"
  case modelUsageRead = "model.usage.read"
}

/// The outcome of a grant decision.
public enum DecisionResult: String, MetricLabelEnum {
  case allowed, denied
}

/// The outcome of a request the coordinator either handles or refuses.
public enum HandlingResult: String, MetricLabelEnum {
  case accepted, refused
}

/// How the scrape listener answered a request: served, or the reason it was refused. Nothing the request carries
/// becomes a value: a request is sorted into one of these.
public enum ScrapeResult: String, MetricLabelEnum {
  case served
  /// No bearer credential, or one not in the form of a token.
  case tokenRequired = "token_required"
  /// A bearer credential that is not the token.
  case tokenMismatch = "token_mismatch"
  case notFound = "not_found"
  case methodNotAllowed = "method_not_allowed"
  case queryNotAllowed = "query_not_allowed"
  case bodyNotAllowed = "body_not_allowed"
  /// An `Accept` header that excludes the text format.
  case notAcceptable = "not_acceptable"
  /// Answered with any other status: a defect, not the caller's.
  case failed
}

/// The kind of a storage error, as SQLite's own kinds are named (`SQLiteError.Kind`), or `other` for an error that is
/// not SQLite's.
public enum StoreErrorKind: String, MetricLabelEnum {
  case busy, constraint, corrupt, full
  case readOnly = "read_only"
  case notADatabase = "not_a_database"
  case cannotOpen = "cannot_open"
  case typeMismatch = "type_mismatch"
  case unsupportedVersion = "unsupported_version"
  case rolledBack = "rolled_back"
  case misuse, other
}

/// A listener of the process: the control API's, or the scrape listener.
public enum ListenerLabel: String, MetricLabelEnum {
  case api, scrape
}

/// Whether an error accepting a connection left the listener open, or closes it.
public enum AcceptErrorKind: String, MetricLabelEnum {
  case recoverable, closing
}

/// The budget a request or hello was refused for: an identity's requests or its hellos.
public enum RateLimitScope: String, MetricLabelEnum {
  case request, handshake
}

/// The outcome of a session handshake.
public enum HandshakeResult: String, MetricLabelEnum {
  case opened, refused
  /// A hello taken whose session ended before its finish opened it: it expired, or was evicted, swept or closed.
  case unfinished
}

/// Whether a failed load of the coordinator's key may pass by itself, and the load be tried again, or says the key
/// is wrong; its cause is logged, not labeled.
public enum KeyLoadFailureKind: String, MetricLabelEnum {
  case transient, definite
}

/// The outcome of an enrollment request; a refusal's reason is logged, not labeled.
public enum EnrollmentResult: String, MetricLabelEnum {
  case received, repeated, refused
}

/// What became of a heartbeat exchange measured for clock offset (docs/spec/time.md, "Measurement"): its sample
/// taken, discarded as no offset fits it, or, on the coordinator, unmatched, the echo naming no answer it holds.
public enum ClockSampleResult: String, MetricLabelEnum {
  case taken, discarded, unmatched
  /// Taken, after the estimate started again (docs/spec/time.md, "Measurement").
  case reset
  /// On the worker, an answer to a heartbeat signed before a step its clock guard saw, which measures nothing.
  case stale

  /// What an exchange did to the estimate.
  package init(_ added: ClockOffsetAddition) {
    switch added {
    case .taken: self = .taken
    case .restarted: self = .reset
    case .discarded: self = .discarded
    }
  }
}

/// What earned a refused heartbeat its credit toward its node's liveness (docs/spec/job-queue.md, "Node liveness"):
/// its signed mark, which showed its node set back, or the recent frame of its node's own session that carried it.
public enum HeartbeatCreditBasis: String, MetricLabelEnum {
  case mark, session
}

/// The outcome of an offer a worker was given.
public enum OfferResult: String, MetricLabelEnum {
  case admitted, refused
}

/// The host's memory-pressure level.
public enum MemoryLevel: String, MetricLabelEnum {
  case warning, critical
}

/// What a worker settled at start from its previous run (docs/spec/worker.md, "Restarts").
public enum RecoveryKind: String, MetricLabelEnum {
  /// An attempt admitted but never asked to start: dropped.
  case droppedAttempt = "dropped_attempt"
  /// A result the previous run left unanswered, delivered since.
  case deliveredResult = "delivered_result"
  /// An attempt told started that never began, confirmed by a heartbeat reply: run, unless its spec has expired.
  case confirmedStart = "confirmed_start"
  /// A run the previous process left executing, which may have run in part: reported `infrastructure_failure`.
  case interruptedRun = "interrupted_run"
  /// A run whose cancel was obeyed before the restart: reported `canceled`.
  case canceledRun = "canceled_run"
}

/// Which of a worker's sessions with the coordinator (docs/spec/worker.md, "Sessions").
public enum WorkerSessionLabel: String, MetricLabelEnum {
  /// The session its heartbeats, starts, results, prekeys and metrics reports travel in.
  case control
  /// The session its claims travel in, each waiting there for work.
  case claim
}

/// How a worker's attempt to hold a session with the coordinator came out (docs/spec/worker.md, "Sessions").
public enum SessionOpenResult: String, MetricLabelEnum {
  /// A session opened.
  case opened
  /// The coordinator refused the hello or the finish.
  case refused
  /// No answer the API defines came back.
  case unreachable
  /// The worker's roster was past its freshness bound, even after the directory was asked for a newer one.
  case rosterStale = "roster_stale"
  /// The responder the coordinator named is not an active node holding `node.route` in the worker's roster.
  case responderNotRouting = "responder_not_routing"
  /// The accept failed a check under the worker's roster.
  case acceptRefused = "accept_refused"
  /// Anything else: the hello could not be signed, or the worker's own store failed.
  case failed
}

/// Why a session the worker held ended, as its client logs it in `session_closed` (docs/spec/session.md, "The
/// client").
public enum SessionEndLabel: String, MetricLabelEnum {
  case closed
  case peerClosed = "peer_closed"
  case frameRejected = "frame_rejected"
  case sessionUnknown = "session_unknown"
  case rosterEntryChanged = "roster_entry_changed"
  case epochChanged = "epoch_changed"
  case responderNotRouting = "responder_not_routing"
  case responderNotServing = "responder_not_serving"
  case rosterStale = "client_roster_stale"
  case sessionAged = "client_session_aged"
  case expiring
  case frameLimit = "frame_limit"
  case exchangeRefused = "exchange_refused"
  case unreachable
}

/// The alerts the engine raises, by their log token.
public enum AlertLabel: String, MetricLabelEnum {
  case rosterRefused = "roster_refused"
  case rosterCheckpointRefused = "roster_checkpoint_refused"
  case rosterForkDetected = "roster_fork_detected"
  case rosterStale = "roster_stale"
  case relayAdmissionRefused = "relay_admission_refused"
  case relayAdmissionStale = "relay_admission_stale"
  case sealingCheckFailed = "sealing_check_failed"
  case nodeWithoutPrekey = "node_without_prekey"
  case jobWithoutRecipient = "job_without_recipient"
  case coordinatorUnreachable = "coordinator_unreachable"
  case attemptsFencedRepeatedly = "attempts_fenced_repeatedly"
  case clockSkewSuspected = "clock_skew_suspected"
  case identityKeyMismatch = "identity_key_mismatch"
  case cancelRefused = "cancel_refused"
  case resultDeliveryUnconfirmed = "result_delivery_unconfirmed"
  case prekeyUnpublished = "prekey_unpublished"
  case prekeyChurn = "prekey_churn"
  case payloadUnsealFailed = "payload_unseal_failed"
  case sessionFrameRejected = "session_frame_rejected"
  case sessionHandshakeRefusals = "session_handshake_refusals"
  case sessionCapacityReached = "session_capacity_reached"
  case sessionSuiteBelowFloor = "session_suite_below_floor"
  case identityRateLimited = "identity_rate_limited"
  case enrollmentResponseRefused = "enrollment_response_refused"
  case enrollmentWithoutToken = "enrollment_without_token"
  case startedWithoutAcknowledgment = "started_without_acknowledgment"
  case schedulingSettingChanged = "scheduling_setting_changed"
  case livenessThresholdsAtEngineDefaults = "liveness_thresholds_at_engine_defaults"
  case clockBehind = "clock_behind"
  case clockSteppedForward = "clock_stepped_forward"
  case clockRefusalsRepeated = "clock_refusals_repeated"
  case clockResetApplied = "clock_reset_applied"
  case clockOffsetWarning = "clock_offset_warning"
  case clockOffsetRefused = "clock_offset_refused"
  case clockOffsetRefusedShare = "clock_offset_refused_share"
  case clockUnmeasuredNodes = "clock_unmeasured_nodes"
  case nodeLivenessCredited = "node_liveness_credited"
  case listenerAddressLost = "listener_address_lost"
  case tuiAuditWriteFailed = "tui_audit_write_failed"
  /// A model gateway stopped serving, its roster entry no longer letting it (docs/spec/gateway.md, "The gateway
  /// node").
  case gatewayNotServing = "gateway_not_serving"
  /// The model provider refused a model gateway's credential, and reading it again gave the same value, or none
  /// (docs/spec/gateway.md, "The provider").
  case modelCredentialRefused = "model_credential_refused"
  /// The coordinator refused more frames of one routed session than the threshold within the window
  /// (docs/operations.md, "Sessions").
  case routedFramesRefused = "routed_frames_refused"
  /// A start was refused for a model gateway's own month: every device is refused until it resets
  /// (docs/spec/gateway.md, "Budgets").
  case modelFleetBudgetReached = "model_fleet_budget_reached"
  /// What a model gateway's month counts reached `model_fleet_budget_alert_percent` of its budget.
  case modelFleetBudgetThreshold = "model_fleet_budget_threshold"
  /// A reply reported an attempt on a model its route gives no price (docs/spec/gateway.md, "Settlement").
  case modelUnpricedModel = "model_unpriced_model"
  /// A model gateway's link to the coordinator has been down longer than `link_down_alert_seconds`
  /// (docs/operations.md, "Gateway metrics").
  case modelLinkDown = "model_link_down"
  /// The coordinator refused a model gateway's sign-in for what dialing again cannot mend, and the gateway dials no
  /// more, or for a clock the two do not agree on.
  case modelLinkSignInRefused = "model_link_sign_in_refused"
  /// A model gateway's link closed for a protocol error, either side's, or for answers the coordinator kept from
  /// being written, again and again.
  case modelLinkProtocolError = "model_link_protocol_error"
}

/// A node's clock standing against the coordinator's offset limits (docs/spec/time.md, "Limits").
extension ClockStanding: MetricLabelEnum {}

/// A clock guard's state (docs/spec/time.md, "States").
public enum ClockStateLabel: String, MetricLabelEnum {
  case ok, holding, behind, unconfirmed, quarantined
}

/// A kind of event a clock guard writes to its event log.
public enum ClockEventLabel: String, MetricLabelEnum {
  case started
  case stateChanged = "state_changed"
  case steppedForward = "stepped_forward"
  case startUnconfirmed = "start_unconfirmed"
  case restored
  case driftDetected = "drift_detected"
  case stepVetoed = "step_vetoed"
  case stepAdopted = "step_adopted"
  case resetApplied = "reset_applied"
  case quarantineCompleted = "quarantine_completed"
}

/// A route of a conversational client's model routing: its built-in ones by name.
public enum RouteLabel: String, MetricLabelEnum {
  case `default`, quick, other
}

/// A source of model responses.
public enum ProviderLabel: String, MetricLabelEnum {
  case anthropic, local, scripted, other
}

/// What became of one request to a model; `fallback` is one that another route's request replaced.
public enum ModelOutcomeLabel: String, MetricLabelEnum {
  case completed, refused, failed, fallback
}

/// Which of a provider's token counts.
public enum TokenKindLabel: String, MetricLabelEnum {
  case input, output
  case cacheRead = "cache_read"
  case cacheWrite = "cache_write"
}

/// A tool of a conversational client.
public enum ToolLabel: String, MetricLabelEnum {
  case fleetHealth = "fleet_health"
  case listNodes = "list_nodes"
  case nodeReport = "node_report"
  case listJobs = "list_jobs"
  case getJob = "get_job"
  case getPolicy = "get_policy"
  case submitDiagnostic = "submit_diagnostic"
  case cancelJob = "cancel_job"
  case other
}

/// What became of one tool call.
public enum ToolOutcomeLabel: String, MetricLabelEnum {
  case ok, refused, declined, denied, interrupted
  case invalidInput = "invalid_input"
  case outcomeUnknown = "outcome_unknown"
}

/// Whether a tool call was allowed to run, and by whom.
public enum ApprovalDecisionLabel: String, MetricLabelEnum {
  case approved, declined
  case approvedSession = "approved_session"
  case autoAllowed = "auto_allowed"
  case deniedByRule = "denied_by_rule"
}

/// How a turn of a conversation ended.
public enum TurnOutcomeLabel: String, MetricLabelEnum {
  case completed, interrupted, refused, failed
  case limitReached = "limit_reached"
}

/// Why a model's provider could not complete a response.
public enum ProviderErrorLabel: String, MetricLabelEnum {
  case unreachable, unauthorized, overloaded, other
  case rateLimited = "rate_limited"
  case badRequest = "bad_request"
  case noCredential = "no_credential"
  case streamEnded = "stream_ended"
  case budgetExhausted = "budget_exhausted"
  case outcomeUnknown = "outcome_unknown"
}

/// Which line of an audit journal: the one before a change runs, or the one saying what became of a call.
public enum AuditLineLabel: String, MetricLabelEnum {
  case started, outcome
}

/// What happened to a run of the client's `ant` helper that the client warns of, each a `tui_ant_*` log token, or
/// `swept`: the client's background kills, after its run's kill, reached a process still in its group, and the group
/// then emptied. That includes a group whose killed members were still exiting when the run's kill ended.
/// `not_exited` is a killed `ant` the client stopped waiting for, as one that cannot be killed.
public enum AntEventLabel: String, MetricLabelEnum {
  case timedOut = "timed_out"
  case outputHeld = "output_held"
  case notStarted = "not_started"
  case leftRunning = "left_running"
  case swept
  case notExited = "not_exited"
}

/// The WebSocket close code a gateway link closed with (docs/spec/link.md, "Transport"), as its number.
public enum LinkCloseLabel: String, MetricLabelEnum {
  case normal = "1000"
  case protocolError = "1002"
  case textMessage = "1003"
  case refused = "1008"
  case tooLarge = "1009"
}

/// What became of a frame of a routed session at the coordinator (docs/spec/session.md, "Routed sessions").
public enum RoutedFrameResult: String, MetricLabelEnum {
  /// Sent on to the responder over its link.
  case forwarded
  /// Shown by the responder's answer to have opened, which moves the session's counter.
  case opened
  /// Refused as over the session's frames a second.
  case refusedRate = "refused_rate"
  /// Refused as its counter is not the one its direction has reached.
  case refusedCounter = "refused_counter"
  /// Refused as the responder holds no link, or one with no room.
  case refusedUnavailable = "refused_unavailable"
  /// Refused as the session has an exchange in flight already.
  case refusedInFlight = "refused_in_flight"
  /// Forwarded, and no answer came that the coordinator could pass on: none within `link_exchange_seconds`, its link
  /// closed first, or what came was no answer. Its session ended.
  case answerLost = "answer_lost"
}

/// What became of a hello or a frame the coordinator sent its gateway as an exchange on a link (docs/spec/link.md,
/// "Limits").
public enum LinkExchangeResult: String, MetricLabelEnum {
  /// The gateway's accept or answer came.
  case answered
  /// Refused before it was sent: the link was full, or not open.
  case refused
  /// No answer came within `link_exchange_seconds`.
  case timedOut = "timed_out"
  /// In flight as its link closed or was replaced.
  case abandoned
}

/// A budget a model gateway's start must fit (docs/spec/gateway.md, "Budgets").
public enum BudgetLabel: String, MetricLabelEnum {
  case deviceDay = "device_day"
  case deviceMonth = "device_month"
  case fleetMonth = "fleet_month"
}

/// How a model gateway settled a request against the budgets (docs/spec/gateway.md, "Settlement"): by the usage the
/// provider reported, at its whole reservation, or at nothing.
public enum SettlementBasisLabel: String, MetricLabelEnum {
  case usage, reservation, none
}

/// What became of a model gateway's usage read, `getModelUsage` (docs/spec/gateway.md, "Reading the journal"):
/// served, or the refusal it was answered.
public enum UsageReadResult: String, MetricLabelEnum {
  /// Answered with the journal's totals.
  case served
  /// Refused 403: the peer holds no grant of `model.usage.read` a session meets, or one that does not cover the query.
  case denied
  /// Refused 400 `invalid_query`.
  case invalid
  /// Refused 429, past `model_usage_reads_per_minute`.
  case rateLimited = "rate_limited"
  /// Refused 503 `store_unavailable`: the journal could not be read.
  case unavailable
  /// Refused 503, past the roster's bound for other work.
  case rosterStale = "roster_stale"
}

/// What dialing a model gateway's link to the coordinator came to (docs/spec/link.md): signed in, refused, or one of
/// the ways a dial gets no answer to its sign-in.
public enum ModelLinkDialResult: String, MetricLabelEnum {
  case signedIn = "signed_in"
  case refused
  /// Upgraded, and no answer to the sign-in came before the link closed or the gateway stopped waiting.
  case unanswered
  /// No connection could be made.
  case unreachable
  /// Answered with something other than the upgrade, as by a coordinator without the link.
  case notUpgraded = "not_upgraded"
  /// Upgraded without naming the link's subprotocol.
  case subprotocolMismatch = "subprotocol_mismatch"
  /// The sign-in could not be signed.
  case signingFailed = "signing_failed"
}

/// The WebSocket close code a model gateway's link closed with, whichever side sent it (docs/spec/link.md,
/// "Transport"), as its number: each a link closes with, each a proxy or a server going away closes with, `other` for
/// any other code, and `none` for a close that carried none.
public enum ModelLinkCloseCodeLabel: String, MetricLabelEnum {
  case normal = "1000"
  case goingAway = "1001"
  case protocolError = "1002"
  case textMessage = "1003"
  case invalidPayload = "1007"
  case refused = "1008"
  case tooLarge = "1009"
  case internalError = "1011"
  case serviceRestart = "1012"
  case tryAgainLater = "1013"
  case badGateway = "1014"
  case other
  case noCode = "none"
}

/// The side of a link that sent what is counted, by the link's names for its two roles.
public enum LinkSideLabel: String, MetricLabelEnum {
  case dialer, listener
}

/// What a hello or a frame the coordinator sent a model gateway on its link is: the gateway's count.
public enum LinkExchangeKindLabel: String, MetricLabelEnum {
  case hello, frame
}

/// What became of a hello or a frame a model gateway took on its link: answered, its answer written whole; abandoned,
/// its link ended first; or ended, the coordinator ending its session first.
public enum ModelLinkExchangeResult: String, MetricLabelEnum {
  case answered, abandoned, ended
}

/// Why a model gateway answered a hello or a frame on its link at once, doing nothing of it: every place under
/// `link_exchanges_in_flight` taken, or a hello whose origin byte is neither origin.
public enum ModelLinkExchangeRefusal: String, MetricLabelEnum {
  case full
  case unknownOrigin = "unknown_origin"
}

/// The reason of an `ended` on a link (docs/spec/link.md, "`ended`"): each the link names, and `other` for a reason
/// this party does not know.
public enum LinkEndLabel: String, MetricLabelEnum {
  case peerClosed = "peer_closed"
  case closed
  case frameRejected = "frame_rejected"
  case frameLimit = "frame_limit"
  case idle
  case aged
  case rosterChanged = "roster_changed"
  case evicted
  case clockReset = "clock_reset"
  case answerLost = "answer_lost"
  case other
}
