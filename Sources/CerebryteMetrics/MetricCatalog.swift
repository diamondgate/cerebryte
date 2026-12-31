import CerebryteCore

/// Every metric the engine exports, compiled in (docs/spec/metrics.md). A name outside it cannot be recorded.
/// Each family's labels say the values they may take; the families' names are the reserved names of
/// `docs/operations.md`, spelled without the exported namespace.
public enum MetricCatalog {
  // MARK: Process

  public static let startTimeSeconds = MetricFamily(
    "start_time_seconds", .gauge, unit: .seconds,
    "Unix time the process started; counters restart from zero then.")
  public static let buildInfo = MetricFamily(
    "build_info", .gauge, "Always 1; the engine version is its label.",
    labels: [LabelSpec(name: "version", domain: .values([CerebryteVersion.current]))])
  public static let metricsSeries = MetricFamily(
    "metrics_series", .gauge, "Series held by this process's registry, beyond its own bookkeeping.")
  public static let metricsSeriesDroppedTotal = MetricFamily(
    "metrics_series_dropped_total", .counter,
    "Samples dropped or moved to node other: past a cap, or with a label value outside its set.",
    labels: [.family])

  public static let metricsReadsTotal = MetricFamily(
    "metrics_reads_total", .counter, "Reads of the metrics inside a session, by operation and result.",
    labels: [.enumeration("operation", OperationLabel.self), .enumeration("result", HandlingResult.self)])

  public static let metricsScrapesTotal = MetricFamily(
    "metrics_scrapes_total", .counter, "Requests to the scrape listener, by how each was answered.",
    labels: [.enumeration("result", ScrapeResult.self)])

  public static let listenerConnections = MetricFamily(
    "listener_connections", .gauge, "Connections a listener holds open.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerAcceptPausedTotal = MetricFamily(
    "listener_accept_paused_total", .counter,
    "Times a listener reached its connection limit and stopped accepting until one closed.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerReadDeadlineClosedTotal = MetricFamily(
    "listener_read_deadline_closed_total", .counter,
    "Connections a listener closed because a request had not arrived whole within its read deadline.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerWriteStallClosedTotal = MetricFamily(
    "listener_write_stall_closed_total", .counter,
    "Connections a listener closed because bytes of their answers went out slower than its rate after its allowance.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerWriteWaitClosedTotal = MetricFamily(
    "listener_write_wait_closed_total", .counter,
    "Connections a listener closed because bytes of their answers waited to be sent, without a break, past its cap.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerWriteAckUnreadTotal = MetricFamily(
    "listener_write_ack_unread_total", .counter,
    "Waits of a listener's answers whose bytes the client acknowledged could not be read, so counted as the kernel took them.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerConnectionsWaiting = MetricFamily(
    "listener_connections_waiting", .gauge,
    "Connections of a listener on which bytes of answers wait to be sent.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerConnectionsUnservedTotal = MetricFamily(
    "listener_connections_unserved_total", .counter,
    "Connections a listener accepted as it stopped and closed without serving them.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerAcceptErrorsTotal = MetricFamily(
    "listener_accept_errors_total", .counter,
    "Errors a listener met accepting a connection, by whether it stayed open or closes.",
    labels: [.enumeration("listener", ListenerLabel.self), .enumeration("kind", AcceptErrorKind.self)])
  public static let listenerIdleClosedTotal = MetricFamily(
    "listener_idle_closed_total", .counter,
    "Connections a listener closed because they were idle past its bound.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerPeerLimitRefusedTotal = MetricFamily(
    "listener_peer_limit_refused_total", .counter,
    "Connections a listener closed unserved because their peer address already held its limit.",
    labels: [.enumeration("listener", ListenerLabel.self)])

  public static let listenerAddressHeld = MetricFamily(
    "listener_address_held", .gauge,
    "1 while an interface that is up holds the one address a listener is bound to, 0 while none does.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerAddressLostTotal = MetricFamily(
    "listener_address_lost_total", .counter, "Times a listener's address stopped being held.",
    labels: [.enumeration("listener", ListenerLabel.self)])
  public static let listenerAddressCheckFailuresTotal = MetricFamily(
    "listener_address_check_failures_total", .counter,
    "Checks of the listeners' addresses that could not read the interfaces.")

  // MARK: Queue

  public static let queueJobs = MetricFamily(
    "queue_jobs", .gauge, "Jobs not yet finished, by state.",
    labels: [.enumeration("state", OpenJobState.self)])
  public static let queueTransitionsTotal = MetricFamily(
    "queue_transitions_total", .counter, "Job state changes, by the state entered and the stable reason.",
    labels: [.enumeration("to", JobStateLabel.self), .enumeration("reason", TransitionReasonLabel.self)])
  public static let queueRejectionsTotal = MetricFamily(
    "queue_rejections_total", .counter, "Requests the queue refused, by operation and reason.",
    labels: [.enumeration("operation", OperationLabel.self), .enumeration("reason", Reason.self)])
  public static let queueOldestWaitSeconds = MetricFamily(
    "queue_oldest_wait_seconds", .gauge, unit: .seconds,
    "How long the oldest queued job of a band has waited.",
    labels: [.enumeration("band", BandLabel.self)])
  public static let queueJobsWithoutRecipient = MetricFamily(
    "queue_jobs_without_recipient", .gauge, "Queued jobs none of whose recipients could be offered the job.")
  public static let queueRosterChangedTotal = MetricFamily(
    "queue_roster_changed_total", .counter,
    "Requests refused because a roster was adopted while they were checked.",
    labels: [.enumeration("object_type", ObjectTypeLabel.self)])
  public static let storeErrorsTotal = MetricFamily(
    "store_errors_total", .counter,
    "Storage errors answered as store_unavailable, by kind, whether or not each was logged.",
    labels: [.enumeration("kind", StoreErrorKind.self)])

  // MARK: Nodes

  public static let nodes = MetricFamily(
    "nodes", .gauge, "Nodes of the roster, by liveness.",
    labels: [.enumeration("liveness", LivenessLabel.self)])
  public static let nodeHeartbeatAgeSeconds = MetricFamily(
    "node_heartbeat_age_seconds", .gauge, unit: .seconds, "Time since the node's last accepted heartbeat.",
    labels: [.node])
  public static let nodeOffersLapsedTotal = MetricFamily(
    "node_offers_lapsed_total", .counter, "Offers to the node that lapsed unstarted.", labels: [.node])
  public static let nodeOverCapacityTotal = MetricFamily(
    "node_over_capacity_total", .counter, "Starts refused because the node's attempts exceeded its capacity.",
    labels: [.node])
  public static let nodeClockRefusalsTotal = MetricFamily(
    "node_clock_refusals_total", .counter, "Offers the node refused because its clock refused new work.",
    labels: [.node])
  public static let nodeExclusionsTotal = MetricFamily(
    "node_exclusions_total", .counter, "Jobs the node was excluded from after repeated refusals.",
    labels: [.node])
  public static let nodeProtocolViolationsTotal = MetricFamily(
    "node_protocol_violations_total", .counter, "Requests of the node that broke the protocol, by reason.",
    labels: [.node, .enumeration("reason", Reason.self)])
  public static let nodeCapacityMemoryBytes = MetricFamily(
    "node_capacity_memory_bytes", .gauge, unit: .bytes,
    "Memory the node last reported it can use for attempts.",
    labels: [.node])
  public static let nodeCapacityCpuMillis = MetricFamily(
    "node_capacity_cpu_millis", .gauge, unit: .millis,
    "CPU, in thousandths of a core, the node last reported.",
    labels: [.node])
  public static let nodeMetricsReportsTotal = MetricFamily(
    "node_metrics_reports_total", .counter, "Workers' metrics reports, by result.",
    labels: [.enumeration("result", HandlingResult.self)])
  public static let nodeMetricsReportAgeSeconds = MetricFamily(
    "node_metrics_report_age_seconds", .gauge, unit: .seconds,
    "Time since the coordinator took the node's newest metrics report.", labels: [.node])
  public static let nodeMetricsSamplesDroppedTotal = MetricFamily(
    "node_metrics_samples_dropped_total", .counter,
    "Samples of a node's reports not kept: unknown to the catalog, or past the caps.", labels: [.node])
  public static let nodeMetricsRunChangesTotal = MetricFamily(
    "node_metrics_run_changes_total", .counter,
    "Reports that replaced a node's held report of another run: its restarts, or two processes under one identity.",
    labels: [.node])

  public static let nodeClockOffsetSeconds = MetricFamily(
    "node_clock_offset_seconds", .gauge, unit: .seconds,
    "The node's clock less the coordinator's, as the coordinator estimates it from heartbeat exchanges.",
    labels: [.node])
  public static let nodeClockOffsetBoundSeconds = MetricFamily(
    "node_clock_offset_bound_seconds", .gauge, unit: .seconds,
    "How far the node's clock offset can be from the coordinator's estimate.", labels: [.node])
  public static let nodeClockSamplesTotal = MetricFamily(
    "node_clock_samples_total", .counter,
    "Heartbeats taken, by what each did to the estimate: taken, discarded, unmatched or reset.",
    labels: [.node, .enumeration("result", ClockSampleResult.self)])
  public static let nodeClockStanding = MetricFamily(
    "node_clock_standing", .gauge,
    "1 for the node's clock standing against the offset limits, 0 for every other.",
    labels: [.node, .enumeration("standing", ClockStanding.self)])
  public static let nodeClockStandings = MetricFamily(
    "node_clock_standings", .gauge, "Nodes heard since the coordinator started, by clock standing.",
    labels: [.enumeration("standing", ClockStanding.self)])
  public static let nodeClockRefusedShareFiring = MetricFamily(
    "node_clock_refused_share_firing", .gauge,
    "1 from a raise of clock_offset_refused_share until it clears, 0 otherwise.")
  public static let nodeClockUnmeasuredNodes = MetricFamily(
    "node_clock_unmeasured_nodes", .gauge,
    "Alive nodes left unmeasured longer than clock_offset_unmeasured_after_seconds.")
  public static let nodeClockUnmeasuredFiring = MetricFamily(
    "node_clock_unmeasured_firing", .gauge,
    "1 from a raise of clock_unmeasured_nodes until it clears, 0 otherwise.")
  public static let nodeClockOffsetWithheldTotal = MetricFamily(
    "node_clock_offset_withheld_total", .counter,
    "Claims and starts refused, and offers and waiting claims ended, for the node's clock standing.",
    labels: [.node])
  public static let nodeHeartbeatsCreditedTotal = MetricFamily(
    "node_heartbeats_credited_total", .counter,
    "Refused heartbeats counted toward the node's liveness, by what earned the credit: a mark that showed the node "
      + "set back, or a recent frame of its own session.",
    labels: [.node, .enumeration("basis", HeartbeatCreditBasis.self)])
  public static let nodeHeartbeatCreditFailuresTotal = MetricFamily(
    "node_heartbeat_credit_failures_total", .counter,
    "Heartbeats that would have counted toward the node's liveness, but could not be recorded.",
    labels: [.node])
  public static let nodeLivenessCreditedNodes = MetricFamily(
    "node_liveness_credited_nodes", .gauge,
    "Nodes not lost only because refused heartbeats counted toward their liveness: node_liveness_credited.")

  // MARK: Authorization and roster

  public static let authzDecisionsTotal = MetricFamily(
    "authz_decisions_total", .counter, "Grant decisions, by verifier, permission, result and denial reason.",
    labels: [
      .enumeration("verifier", VerifierLabel.self), .enumeration("permission", PermissionLabel.self),
      .enumeration("result", DecisionResult.self), .enumeration("reason", Reason.self),
    ])
  public static let authzRosterVersion = MetricFamily(
    "authz_roster_version", .gauge, "Version of the roster the verifier holds.",
    labels: [.enumeration("verifier", VerifierLabel.self)])
  public static let authzRosterAgeSeconds = MetricFamily(
    "authz_roster_age_seconds", .gauge, unit: .seconds, "Age of the verifier's newest roster checkpoint.",
    labels: [.enumeration("verifier", VerifierLabel.self)])
  public static let rosterEpoch = MetricFamily("roster_epoch", .gauge, "Epoch of the roster held.")
  public static let rosterChainLength = MetricFamily(
    "roster_chain_length", .gauge, "Rosters in the held chain.")
  public static let rosterLoadSeconds = MetricFamily(
    "roster_load_seconds", .gauge, unit: .seconds,
    "How long the last load and verification of the chain took.")
  public static let rosterAdoptionsTotal = MetricFamily(
    "roster_adoptions_total", .counter, "Rosters adopted, by where they came from.",
    labels: [.enumeration("source", RosterSourceLabel.self)])
  public static let rosterRejectionsTotal = MetricFamily(
    "roster_rejections_total", .counter, "Rosters refused, by source and reason.",
    labels: [.enumeration("source", RosterSourceLabel.self), .enumeration("reason", Reason.self)])
  public static let rosterCheckpointRejectionsTotal = MetricFamily(
    "roster_checkpoint_rejections_total", .counter, "Roster checkpoints refused, by source and reason.",
    labels: [.enumeration("source", RosterSourceLabel.self), .enumeration("reason", Reason.self)])
  public static let relayAdmissionRejectionsTotal = MetricFamily(
    "relay_admission_rejections_total", .counter, "Relay admission records refused, by source and reason.",
    labels: [.enumeration("source", RosterSourceLabel.self), .enumeration("reason", Reason.self)])
  public static let relayAdmissionKeptTotal = MetricFamily(
    "relay_admission_kept_total", .counter, "Relay admission records kept, each replacing the one held.")
  public static let relayAdmissionAgeSeconds = MetricFamily(
    "relay_admission_age_seconds", .gauge, unit: .seconds, "Age of the relay admission record held.")
  public static let rosterDeliveredTotal = MetricFamily(
    "roster_delivered_total", .counter, "Rosters sent to nodes with heartbeat replies.")
  public static let rosterDeliveryBytes = MetricFamily(
    "roster_delivery_bytes", .gauge, unit: .bytes, "Size of the last roster delivery.")

  // MARK: Sealing

  public static let prekeyAgeSeconds = MetricFamily(
    "prekey_age_seconds", .gauge, unit: .seconds, "Age of the newest valid prekey held for the node.",
    labels: [.node])
  public static let prekeyPublicationsTotal = MetricFamily(
    "prekey_publications_total", .counter, "Prekey publications, by result and refusal reason.",
    labels: [.enumeration("result", HandlingResult.self), .enumeration("reason", Reason.self)])
  public static let prekeysHeld = MetricFamily("prekeys_held", .gauge, "Valid prekeys held.")
  public static let sealedPayloadRejectsTotal = MetricFamily(
    "sealed_payload_rejects_total", .counter, "Sealed payloads refused, by verifier and reason.",
    labels: [.enumeration("verifier", VerifierLabel.self), .enumeration("reason", Reason.self)])
  public static let sealRecipients = MetricFamily(
    "seal_recipients", .gauge, "Nodes a job's payload could be sealed to, at the last submission.")
  public static let directoryRequestsTotal = MetricFamily(
    "directory_requests_total", .counter, "Directory requests, by result.",
    labels: [.enumeration("result", HandlingResult.self)])
  public static let sealingChecksFailedTotal = MetricFamily(
    "sealing_checks_failed_total", .counter, "Sealing checks that failed, by check.",
    labels: [.enumeration("check", SealingCheckLabel.self)])

  // MARK: Sessions and enrollment

  public static let handshakesTotal = MetricFamily(
    "handshakes_total", .counter, "Session handshakes, by result.",
    labels: [.enumeration("result", HandshakeResult.self)])
  public static let handshakeSeconds = MetricFamily(
    "handshake_seconds", .summary, unit: .seconds, "Time to open a session, as a count and a sum.")
  public static let sessionsActive = MetricFamily("sessions_active", .gauge, "Open sessions.")
  public static let envelopeRejectsTotal = MetricFamily(
    "envelope_rejects_total", .counter,
    "Hellos, finishes and frames that failed their checks, and hellos refused relay_not_allowed, by reason.",
    labels: [.enumeration("reason", Reason.self)])
  public static let replayRejectsTotal = MetricFamily(
    "replay_rejects_total", .counter, "Session objects refused as replays.")
  public static let rateLimitRefusalsTotal = MetricFamily(
    "rate_limit_refusals_total", .counter,
    "Requests and hellos refused as over their identity's budget, by scope.",
    labels: [.enumeration("scope", RateLimitScope.self)])
  public static let verificationBusyTotal = MetricFamily(
    "verification_busy_total", .counter,
    "Hellos and requests refused as more checks of unauthenticated signatures ran than allowed, by operation.",
    labels: [.enumeration("operation", OperationLabel.self)])
  public static let sessionRequiredTotal = MetricFamily(
    "session_required_total", .counter,
    "Signed requests refused outside a session as sessions are required, by operation.",
    labels: [.enumeration("operation", OperationLabel.self)])
  public static let transportRefusalsTotal = MetricFamily(
    "transport_refusals_total", .counter,
    "Requests refused as their origin may not ask their operation, inside a session or outside one, by operation.",
    labels: [.enumeration("operation", OperationLabel.self)])
  public static let coordinatorKeyLoadFailuresTotal = MetricFamily(
    "coordinator_key_load_failures_total", .counter,
    "Loads of the coordinator's key, to answer sessions, that failed, by whether the failure may pass.",
    labels: [.enumeration("reason", KeyLoadFailureKind.self)])
  public static let enrollmentAttemptsTotal = MetricFamily(
    "enrollment_attempts_total", .counter, "Enrollment requests, by result.",
    labels: [.enumeration("result", EnrollmentResult.self)])
  public static let enrollmentPending = MetricFamily(
    "enrollment_pending", .gauge, "Enrollment requests held with no response whose slot has not expired.")

  // MARK: Clock

  public static let clockState = MetricFamily(
    "clock_state", .gauge, "1 for the clock guard's state, 0 for every other.",
    labels: [.enumeration("state", ClockStateLabel.self)])
  public static let clockHighWaterTimestampSeconds = MetricFamily(
    "clock_high_water_timestamp_seconds", .gauge, unit: .seconds,
    "Unix time of the clock guard's mark: the latest time the node has trusted.")
  public static let clockBehindSeconds = MetricFamily(
    "clock_behind_seconds", .gauge, unit: .seconds, "How far the system clock is behind the mark; 0 when not."
  )
  public static let clockEventsTotal = MetricFamily(
    "clock_events_total", .counter,
    "Clock guard events, by kind; each flap of a spell counts, though the event log keeps only its first change and summary.",
    labels: [.enumeration("event", ClockEventLabel.self)])
  public static let clockReadRetriesTotal = MetricFamily(
    "clock_read_retries_total", .counter,
    "Clock guard samples taken again, the monotonic clock having moved past the spread limit across one.")
  public static let clockReadExhaustedTotal = MetricFamily(
    "clock_read_exhausted_total", .counter,
    "Clock guard readings whose every sample was past the spread limit: each judged nothing.")
  public static let clockWorkRefusedTotal = MetricFamily(
    "clock_work_refused_total", .counter,
    "Requests refused while the clock guard refuses new work, by operation.",
    labels: [.enumeration("operation", OperationLabel.self)])
  public static let clockResetPublishedTotal = MetricFamily(
    "clock_reset_published_total", .counter,
    "Clock resets the coordinator took: held for the node each names, or applied to its own mark.")
  public static let clockResetRefusedTotal = MetricFamily(
    "clock_reset_refused_total", .counter, "Clock resets refused, by reason.",
    labels: [.enumeration("reason", Reason.self)])
  public static let clockResetAppliedTotal = MetricFamily(
    "clock_reset_applied_total", .counter, "Clock resets the node applied to its own mark.")
  public static let clockOffsetSeconds = MetricFamily(
    "clock_offset_seconds", .gauge, unit: .seconds,
    "The coordinator's clock less this node's, as this node estimates it from its heartbeat exchanges.")
  public static let clockOffsetBoundSeconds = MetricFamily(
    "clock_offset_bound_seconds", .gauge, unit: .seconds,
    "How far the coordinator's clock less this node's can be from the estimate.")
  public static let clockRoundTripSeconds = MetricFamily(
    "clock_round_trip_seconds", .gauge, unit: .seconds,
    "The latest heartbeat exchange's time between this node and the coordinator: its wait less the coordinator's hold."
  )
  public static let clockSamplesTotal = MetricFamily(
    "clock_samples_total", .counter,
    "Answers this node measured, by result: taken, discarded, reset or stale.",
    labels: [.enumeration("result", ClockSampleResult.self)])
  public static let clockOffsetMeasured = MetricFamily(
    "clock_offset_measured", .gauge,
    "1 once this node's estimate since it started has been within its refuse limit, and it takes work; 0 until then."
  )
  public static let clockStanding = MetricFamily(
    "clock_standing", .gauge,
    "1 for this node's clock standing as the coordinator last reported it, 0 for every other.",
    labels: [.enumeration("standing", ClockStanding.self)])

  // MARK: Alerts

  public static let alertsTotal = MetricFamily(
    "alerts_total", .counter, "Alerts raised, by token.", labels: [.enumeration("alert", AlertLabel.self)])
  public static let alertLastRaisedTimestampSeconds = MetricFamily(
    "alert_last_raised_timestamp_seconds", .gauge, unit: .seconds, "Unix time each alert was last raised.",
    labels: [.enumeration("alert", AlertLabel.self)])

  // MARK: Worker

  public static let workerSystemReserveBytes = MetricFamily(
    "worker_system_reserve_bytes", .gauge, unit: .bytes, "Memory the worker keeps for the host.")
  public static let workerMemoryPressureEventsTotal = MetricFamily(
    "worker_memory_pressure_events_total", .counter, "Memory-pressure events while attempts ran, by level.",
    labels: [.enumeration("level", MemoryLevel.self)])
  public static let workerSwapUsedBytes = MetricFamily(
    "worker_swap_used_bytes", .gauge, unit: .bytes, "Swap in use when last read while attempts ran.")
  public static let workerRequestsResentTotal = MetricFamily(
    "worker_requests_resent_total", .counter,
    "Requests signed again after a refusal, by object type and reason.",
    labels: [.enumeration("object_type", ObjectTypeLabel.self), .enumeration("reason", Reason.self)])
  public static let workerOffersTotal = MetricFamily(
    "worker_offers_total", .counter, "Offers the worker was given, by result and refusal reason.",
    labels: [.enumeration("result", OfferResult.self), .enumeration("reason", Reason.self)])
  public static let workerVerificationFailuresTotal = MetricFamily(
    "worker_verification_failures_total", .counter,
    "Objects the worker refused to act on, by type and reason.",
    labels: [.enumeration("object_type", ObjectTypeLabel.self), .enumeration("reason", Reason.self)])
  public static let workerOutboxResults = MetricFamily(
    "worker_outbox_results", .gauge, "Results waiting in the outbox.")
  public static let workerOutboxRetriesTotal = MetricFamily(
    "worker_outbox_retries_total", .counter,
    "Results sent again, by the reason the last send did not settle.",
    labels: [.enumeration("reason", Reason.self)])
  public static let workerRestartRecoveriesTotal = MetricFamily(
    "worker_restart_recoveries_total", .counter, "Work settled at start from the previous run, by kind.",
    labels: [.enumeration("kind", RecoveryKind.self)])
  public static let workerAttemptsRunning = MetricFamily(
    "worker_attempts_running", .gauge, "Attempts running now.")
  public static let workerCapacityMemoryBytes = MetricFamily(
    "worker_capacity_memory_bytes", .gauge, unit: .bytes, "Memory the worker reports it can use for attempts."
  )
  public static let workerCapacityCpuMillis = MetricFamily(
    "worker_capacity_cpu_millis", .gauge, unit: .millis, "CPU, in thousandths of a core, the worker reports.")
  public static let workerCoordinatorUnansweredSeconds = MetricFamily(
    "worker_coordinator_unanswered_seconds", .gauge, unit: .seconds,
    "Time since the coordinator last accepted a heartbeat.")
  public static let workerSessionsOpenedTotal = MetricFamily(
    "worker_sessions_opened_total", .counter,
    "Sessions with the coordinator the worker opened, or failed to, by session and result.",
    labels: [
      .enumeration("session", WorkerSessionLabel.self), .enumeration("result", SessionOpenResult.self),
    ])
  public static let workerSessionReopensTotal = MetricFamily(
    "worker_session_reopens_total", .counter,
    "Sessions the worker opened after one ended, by session and why the one before ended.",
    labels: [.enumeration("session", WorkerSessionLabel.self), .enumeration("reason", SessionEndLabel.self)])

  // MARK: Model gateway

  public static let modelRefusalsTotal = MetricFamily(
    "model_refusals_total", .counter,
    "Model request starts a gateway refused for a limit of its own, by reason: over_capacity, rate_limited and "
      + "quota_exceeded.",
    labels: [.enumeration("reason", Reason.self)])
  public static let modelRepliesEvictedTotal = MetricFamily(
    "model_replies_evicted_total", .counter,
    "Replies read to their end that a gateway let go before their retention passed, to keep model_retained_bytes."
  )

  // MARK: Conversational client

  public static let tuiModelRequestsTotal = MetricFamily(
    "tui_model_requests_total", .counter,
    "Requests to a model, by route, provider and outcome; an interrupted one is not counted.",
    labels: [
      .enumeration("route", RouteLabel.self), .enumeration("provider", ProviderLabel.self),
      .enumeration("outcome", ModelOutcomeLabel.self),
    ])
  public static let tuiModelRequestSeconds = MetricFamily(
    "tui_model_request_seconds", .summary, unit: .seconds,
    "Time a request to a model took, as a count and a sum.",
    labels: [.enumeration("route", RouteLabel.self)])
  public static let tuiToolCallSeconds = MetricFamily(
    "tui_tool_call_seconds", .summary, unit: .seconds,
    "Time a tool that ran took, as a count and a sum.", labels: [.enumeration("tool", ToolLabel.self)])
  public static let tuiTokensTotal = MetricFamily(
    "tui_tokens_total", .counter, "Tokens the model's provider reported, by route and kind.",
    labels: [.enumeration("route", RouteLabel.self), .enumeration("kind", TokenKindLabel.self)])
  public static let tuiToolCallsTotal = MetricFamily(
    "tui_tool_calls_total", .counter, "The model's tool calls, run or not, by tool and outcome.",
    labels: [.enumeration("tool", ToolLabel.self), .enumeration("outcome", ToolOutcomeLabel.self)])
  public static let tuiApprovalsTotal = MetricFamily(
    "tui_approvals_total", .counter, "Permission decisions on tool calls, by tool and decision.",
    labels: [.enumeration("tool", ToolLabel.self), .enumeration("decision", ApprovalDecisionLabel.self)])
  public static let tuiTurnsTotal = MetricFamily(
    "tui_turns_total", .counter, "Turns of a conversation, by how each ended.",
    labels: [.enumeration("outcome", TurnOutcomeLabel.self)])
  public static let tuiProviderErrorsTotal = MetricFamily(
    "tui_provider_errors_total", .counter, "Model requests that failed, by provider and reason.",
    labels: [.enumeration("provider", ProviderLabel.self), .enumeration("reason", ProviderErrorLabel.self)])

  public static let tuiAuditWriteFailuresTotal = MetricFamily(
    "tui_audit_write_failures_total", .counter, "Lines the audit journal could not be written, by line.",
    labels: [.enumeration("line", AuditLineLabel.self)])
  public static let tuiAntEventsTotal = MetricFamily(
    "tui_ant_events_total", .counter,
    "Runs of the ant helper the client warns of, every one, by event; each event's log line is written once a run.",
    labels: [.enumeration("event", AntEventLabel.self)])

  // MARK: Gateway link

  public static let routedFramesTotal = MetricFamily(
    "routed_frames_total", .counter, "Frames of routed sessions, by what became of each at the coordinator.",
    labels: [.enumeration("result", RoutedFrameResult.self)])
  public static let gatewayLinks = MetricFamily(
    "gateway_links", .gauge, "Links the model gateways hold to the coordinator.")
  public static let gatewayLinkSignInsTotal = MetricFamily(
    "gateway_link_sign_ins_total", .counter,
    "Sign-ins that opened a gateway link, by whether each was accepted.",
    labels: [.enumeration("result", HandlingResult.self)])
  public static let gatewayLinkClosesTotal = MetricFamily(
    "gateway_link_closes_total", .counter, "Gateway links closed, by the WebSocket close code.",
    labels: [.enumeration("code", LinkCloseLabel.self)])
  public static let routedSessionsActive = MetricFamily(
    "routed_sessions_active", .gauge, "Open routed sessions, which sessions_active counts too.")
  public static let linkExchangesInFlight = MetricFamily(
    "link_exchanges_in_flight", .gauge, "Hellos and frames sent on the gateway links and not yet answered.")
  public static let linkQueuedBytes = MetricFamily(
    "link_queued_bytes", .gauge, unit: .bytes, "Bytes queued on the gateway links and not yet written.")
  public static let gatewayLinkSignInRefusalsTotal = MetricFamily(
    "gateway_link_sign_in_refusals_total", .counter, "Sign-ins on gateway links refused, by reason.",
    labels: [.enumeration("reason", Reason.self)])
  public static let linkExchangesTotal = MetricFamily(
    "link_exchanges_total", .counter, "Hellos and frames sent on the gateway links, by what each came to.",
    labels: [.enumeration("result", LinkExchangeResult.self)])
  public static let linkLateAnswersTotal = MetricFamily(
    "link_late_answers_total", .counter,
    "Accepts and answers on the gateway links for no exchange in flight, as ones too late, ignored.")

  // MARK: Model gateway spending

  public static let modelBudgetRefusalsTotal = MetricFamily(
    "model_budget_refusals_total", .counter,
    "Model request starts a gateway refused quota_exceeded, by budget.",
    labels: [.enumeration("budget", BudgetLabel.self)])
  public static let modelSettlementsTotal = MetricFamily(
    "model_settlements_total", .counter, "Model requests a gateway settled against its budgets, by basis.",
    labels: [.enumeration("basis", SettlementBasisLabel.self)])
  public static let modelChargedMicrousdTotal = MetricFamily(
    "model_charged_microusd_total", .counter,
    "Millionths of a USD a gateway charged its model requests against the budgets as it settled them, by basis.",
    labels: [.enumeration("basis", SettlementBasisLabel.self)])
  public static let modelReleasedMicrousdTotal = MetricFamily(
    "model_released_microusd_total", .counter,
    "Millionths of a USD of model requests' reservations a gateway let go back to the budgets as it settled them."
  )
  public static let modelTokensTotal = MetricFamily(
    "model_tokens_total", .counter,
    "Tokens the provider reported for every model reply whose usage a gateway read and journaled, priced or not, "
      + "by kind.",
    labels: [.enumeration("kind", TokenKindLabel.self)])
  public static let modelFleetMonthChargedMicrousd = MetricFamily(
    "model_fleet_month_charged_microusd", .gauge,
    "Millionths of a USD a gateway's UTC month counts against its budget, running requests at their reservation."
  )
  public static let modelFleetMonthBudgetMicrousd = MetricFamily(
    "model_fleet_month_budget_microusd", .gauge,
    "A gateway's budget for its UTC month in millionths of a USD; absent when it is unlimited.")
  public static let modelUnpricedRepliesTotal = MetricFamily(
    "model_unpriced_replies_total", .counter,
    "Model requests a gateway settled at their reservation for an attempt on a model their route gives no price."
  )
  public static let modelUsagePrunedTotal = MetricFamily(
    "model_usage_pruned_total", .counter, "Rows of a gateway's usage journal let go past its retention.")
  public static let modelUsageJournalRows = MetricFamily(
    "model_usage_journal_rows", .gauge, "Rows a gateway's usage journal holds.")
  public static let modelUsageReadsTotal = MetricFamily(
    "model_usage_reads_total", .counter,
    "Usage reads a gateway answered, each once, by result: served, denied, invalid, rate_limited, unavailable or "
      + "roster_stale.",
    labels: [.enumeration("result", UsageReadResult.self)])

  // MARK: Model gateway link

  public static let modelLinkUp = MetricFamily(
    "model_link_up", .gauge, "1 while a model gateway's link to the coordinator is signed in, 0 otherwise.")
  public static let modelLinkDialsTotal = MetricFamily(
    "model_link_dials_total", .counter,
    "Dials of a model gateway's link to the coordinator, by what each came to.",
    labels: [.enumeration("result", ModelLinkDialResult.self)])
  public static let modelLinkSignInRefusalsTotal = MetricFamily(
    "model_link_sign_in_refusals_total", .counter,
    "Sign-ins of a model gateway's link the coordinator refused, by reason.",
    labels: [.enumeration("reason", Reason.self)])
  public static let modelLinkClosesTotal = MetricFamily(
    "model_link_closes_total", .counter,
    "Closes of a model gateway's link to the coordinator, by close code and the side that sent it.",
    labels: [.enumeration("code", ModelLinkCloseCodeLabel.self), .enumeration("sent_by", LinkSideLabel.self)])
  public static let modelLinkExchangesInFlight = MetricFamily(
    "model_link_exchanges_in_flight", .gauge,
    "Hellos and frames a model gateway took on its link whose answers are not yet written whole.")
  public static let modelLinkExchangesTotal = MetricFamily(
    "model_link_exchanges_total", .counter,
    "Hellos and frames a model gateway took on its link, by kind and by what each came to.",
    labels: [
      .enumeration("kind", LinkExchangeKindLabel.self), .enumeration("result", ModelLinkExchangeResult.self),
    ])
  public static let modelLinkExchangeRefusalsTotal = MetricFamily(
    "model_link_exchange_refusals_total", .counter,
    "Hellos and frames a model gateway answered at once on its link, doing nothing of them, by reason.",
    labels: [.enumeration("reason", ModelLinkExchangeRefusal.self)])
  public static let modelLinkEndsSentTotal = MetricFamily(
    "model_link_ends_sent_total", .counter, "Ends of sessions a model gateway told on its link, by reason.",
    labels: [.enumeration("reason", LinkEndLabel.self)])
  public static let modelLinkEndsReceivedTotal = MetricFamily(
    "model_link_ends_received_total", .counter,
    "Ends of sessions the coordinator told a model gateway on its link, by reason.",
    labels: [.enumeration("reason", LinkEndLabel.self)])
  public static let modelLinkUnknownSessionEndsTotal = MetricFamily(
    "model_link_unknown_session_ends_total", .counter,
    "Ends the coordinator told a model gateway on its link of sessions the gateway did not hold, ignored.")
  public static let modelLinkEchoesCoalescedTotal = MetricFamily(
    "model_link_echoes_coalesced_total", .counter,
    "Pings a model gateway left unanswered on its link while it could not write, a later one answered instead."
  )
  public static let modelLinkSignInRefusedFiring = MetricFamily(
    "model_link_sign_in_refused_firing", .gauge,
    "1 from a raise of model_link_sign_in_refused a dial cannot mend until a sign-in passes, 0 otherwise.")

  /// Every family, in the order above.
  public static let all: [MetricFamily] = [
    startTimeSeconds, buildInfo, metricsSeries, metricsSeriesDroppedTotal, metricsReadsTotal,
    metricsScrapesTotal, listenerConnections, listenerAcceptPausedTotal, listenerReadDeadlineClosedTotal,
    listenerWriteStallClosedTotal, listenerWriteWaitClosedTotal, listenerWriteAckUnreadTotal,
    listenerConnectionsWaiting,
    listenerConnectionsUnservedTotal, listenerAcceptErrorsTotal, listenerIdleClosedTotal,
    listenerPeerLimitRefusedTotal, listenerAddressHeld, listenerAddressLostTotal,
    listenerAddressCheckFailuresTotal,
    queueJobs, queueTransitionsTotal, queueRejectionsTotal, queueOldestWaitSeconds, queueJobsWithoutRecipient,
    queueRosterChangedTotal,
    nodes, nodeHeartbeatAgeSeconds, nodeOffersLapsedTotal, nodeOverCapacityTotal, nodeClockRefusalsTotal,
    nodeExclusionsTotal,
    nodeProtocolViolationsTotal, nodeCapacityMemoryBytes, nodeCapacityCpuMillis, nodeMetricsReportsTotal,
    nodeMetricsReportAgeSeconds, nodeMetricsSamplesDroppedTotal, nodeMetricsRunChangesTotal,
    nodeClockOffsetSeconds, nodeClockOffsetBoundSeconds, nodeClockSamplesTotal, nodeClockStanding,
    nodeClockStandings, nodeClockRefusedShareFiring, nodeClockUnmeasuredNodes, nodeClockUnmeasuredFiring,
    nodeClockOffsetWithheldTotal,
    nodeHeartbeatsCreditedTotal,
    nodeHeartbeatCreditFailuresTotal, nodeLivenessCreditedNodes, storeErrorsTotal,
    authzDecisionsTotal, authzRosterVersion, authzRosterAgeSeconds, rosterEpoch, rosterChainLength,
    rosterLoadSeconds, rosterAdoptionsTotal, rosterRejectionsTotal, rosterCheckpointRejectionsTotal,
    relayAdmissionRejectionsTotal, relayAdmissionKeptTotal, relayAdmissionAgeSeconds,
    rosterDeliveredTotal, rosterDeliveryBytes,
    prekeyAgeSeconds, prekeyPublicationsTotal, prekeysHeld, sealedPayloadRejectsTotal, sealRecipients,
    directoryRequestsTotal, sealingChecksFailedTotal,
    handshakesTotal, handshakeSeconds, sessionsActive, envelopeRejectsTotal, replayRejectsTotal,
    rateLimitRefusalsTotal, verificationBusyTotal, sessionRequiredTotal, transportRefusalsTotal,
    coordinatorKeyLoadFailuresTotal,
    enrollmentAttemptsTotal, enrollmentPending,
    clockState, clockHighWaterTimestampSeconds, clockBehindSeconds, clockEventsTotal, clockReadRetriesTotal,
    clockReadExhaustedTotal, clockWorkRefusedTotal,
    clockResetPublishedTotal, clockResetRefusedTotal, clockResetAppliedTotal, clockOffsetSeconds,
    clockOffsetBoundSeconds, clockRoundTripSeconds, clockSamplesTotal, clockOffsetMeasured, clockStanding,
    alertsTotal, alertLastRaisedTimestampSeconds,
    workerSystemReserveBytes, workerMemoryPressureEventsTotal, workerSwapUsedBytes, workerRequestsResentTotal,
    workerOffersTotal, workerVerificationFailuresTotal, workerOutboxResults, workerOutboxRetriesTotal,
    workerRestartRecoveriesTotal, workerAttemptsRunning, workerCapacityMemoryBytes, workerCapacityCpuMillis,
    workerCoordinatorUnansweredSeconds, workerSessionsOpenedTotal, workerSessionReopensTotal,
    modelRefusalsTotal, modelRepliesEvictedTotal,
    tuiModelRequestsTotal, tuiModelRequestSeconds, tuiToolCallSeconds, tuiTokensTotal, tuiToolCallsTotal,
    tuiApprovalsTotal, tuiTurnsTotal, tuiProviderErrorsTotal,
    tuiAuditWriteFailuresTotal, tuiAntEventsTotal,
    routedFramesTotal, gatewayLinks, gatewayLinkSignInsTotal, gatewayLinkClosesTotal, routedSessionsActive,
    linkExchangesInFlight, linkQueuedBytes, gatewayLinkSignInRefusalsTotal, linkExchangesTotal,
    linkLateAnswersTotal,
    modelBudgetRefusalsTotal, modelSettlementsTotal, modelChargedMicrousdTotal, modelReleasedMicrousdTotal,
    modelTokensTotal, modelFleetMonthChargedMicrousd, modelFleetMonthBudgetMicrousd,
    modelUnpricedRepliesTotal, modelUsagePrunedTotal, modelUsageJournalRows, modelUsageReadsTotal,
    modelLinkUp, modelLinkDialsTotal, modelLinkSignInRefusalsTotal, modelLinkClosesTotal,
    modelLinkExchangesInFlight, modelLinkExchangesTotal, modelLinkExchangeRefusalsTotal,
    modelLinkEndsSentTotal,
    modelLinkEndsReceivedTotal, modelLinkUnknownSessionEndsTotal, modelLinkEchoesCoalescedTotal,
    modelLinkSignInRefusedFiring,
  ]

  /// The families a worker reports to the coordinator: the worker section.
  public static let reported: [MetricFamily] = [
    workerSystemReserveBytes, workerMemoryPressureEventsTotal, workerSwapUsedBytes, workerRequestsResentTotal,
    workerOffersTotal, workerVerificationFailuresTotal, workerOutboxResults, workerOutboxRetriesTotal,
    workerRestartRecoveriesTotal, workerAttemptsRunning, workerCapacityMemoryBytes, workerCapacityCpuMillis,
    workerCoordinatorUnansweredSeconds, workerSessionsOpenedTotal, workerSessionReopensTotal,
  ]

  /// The family with this name (without the namespace), if the catalog has it.
  public static func family(named name: String) -> MetricFamily? { all.first { $0.name == name } }
}
