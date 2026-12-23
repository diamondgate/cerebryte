import CerebryteJobs

/// Job states (docs/spec/job-queue.md).
public enum JobState: String, Codable, Sendable, CaseIterable {
  case queued, assigned, running
  case cancelRequested = "cancel_requested"
  case succeeded, failed, canceled, expired
  /// A side-effects job whose run may or may not have happened. Waits for the operator.
  case outcomeUnknown = "outcome_unknown"

  /// Terminal states never change; the database refuses it too.
  public var isTerminal: Bool { [.succeeded, .failed, .canceled, .expired].contains(self) }
}

public enum AttemptState: String, Codable, Sendable, CaseIterable {
  case offered, running, succeeded, failed, canceled
  /// Offered, never started: the offer timed out, the node went suspect, or the spec expired.
  case abandoned
  /// The worker refused the job before starting it.
  case refused
  /// The coordinator stopped tracking it: its node was lost, or it ran past its runtime deadline. Its node
  /// may still report a late result if that left the job `outcome_unknown`.
  case lost

  /// At most one live attempt per job.
  public var isLive: Bool { self == .offered || self == .running }
}

/// Why a job changed state, or why the coordinator acted on one of its attempts. Stable: stored in the
/// decision log and used as metric labels.
public enum TransitionReason: String, Codable, Sendable, CaseIterable {
  case submitted
  /// As `submitted`, under a development roster; recorded on every such acceptance.
  case submittedUnderDevelopmentKey = "submitted_under_development_key"
  case offered, started
  /// The node listed an offer in a heartbeat, asking to start it, and was told `started`: while the offer
  /// stood, or late for a held side-effects offer.
  case startedByHeartbeat = "started_by_heartbeat"
  case specExpired = "spec_expired"
  case canceledBySubmitter = "canceled_by_submitter"
  case cancelRequested = "cancel_requested"
  case canceledByWorker = "canceled_by_worker"
  case submitterNotActive = "submitter_not_active"
  case offerTimedOut = "offer_timed_out"
  case nodeSuspect = "node_suspect"
  /// The node asked to start an offer its grants no longer allow (docs/spec/job-queue.md, "What the
  /// coordinator checks"). It never ran, so the job is requeued with no retry counted and no exclusion.
  case startNotPermitted = "start_not_permitted"
  /// The node refused the offer because its clock refuses new work (docs/spec/time.md): it never ran, so the job
  /// is requeued with no retry counted and no exclusion.
  case clockRefused = "clock_refused"
  /// The coordinator ended the offer because the node's clock standing is `refused` (docs/spec/time.md,
  /// "Limits"): it never ran, so the job is requeued with no retry counted and no exclusion.
  case clockOffset = "clock_offset"
  /// Refused at start because the node's live attempts exceed what it reports itself; counts toward excluding
  /// the node from the job.
  case overCapacity = "over_capacity"
  case refusedByWorker = "refused_by_worker"
  case succeeded
  case jobFailed = "job_failed"
  case infrastructureFailure = "infrastructure_failure"
  case nodeLost = "node_lost"
  case retriesExhausted = "retries_exhausted"
  case expiredBeforeRetry = "expired_before_retry"
  /// The attempt ran longer than `max_runtime_seconds` plus the runtime grace: an infrastructure failure.
  case runtimeExceeded = "runtime_exceeded"
  /// The node reported a result for an attempt it was never told `started`: a protocol violation, logged on
  /// the node, never in the job's history.
  case startedWithoutAcknowledgment = "started_without_acknowledgment"
  /// The assigned node's result for an outcome-unknown job, arriving after the node was lost.
  case lateResult = "late_result"
  /// The assigned node's `refused` for an outcome-unknown job's attempt it was never told to start: taken on its
  /// signed word that it never ran it.
  case lateRefusal = "late_refusal"
  /// Stop instructions the coordinator gave on its own word (docs/spec/job-queue.md, "Fencing"). A fence for
  /// another node's attempt is logged on the reporting node, not in the job's history.
  case fencedSuperseded = "fenced_superseded"
  case fencedNotAssignedToNode = "fenced_not_assigned_to_node"
}

/// What happened to a job.
enum QueueEvent: Equatable {
  case offered
  case specExpired
  case cancel
  case submitterNotActive
  case started
  case startedByHeartbeat
  /// The offer was never started: `offerTimedOut`, `nodeSuspect`, `startNotPermitted`, `overCapacity`,
  /// `clockRefused` or `clockOffset`.
  case offerAbandoned(TransitionReason)
  case refused
  /// A worker's result other than `refused`.
  case result(Outcome)
  case nodeLost
  case runtimeExceeded
  /// The assigned node's result for an attempt lost while running a `side_effects` job.
  case lateResult(Outcome)
  /// A cancel while the job's offer is held, or after its node was told to stop it for the spec's expiry: it
  /// waits for the node, and wins over the expiry.
  case cancelWhileHeld
  /// The node listed its held offer after the spec expired: told to stop, the job waits for its answer.
  case stoppedAfterExpiry
  /// The node showed it never ran the attempt (not listing it, a start request or a refusal) while a cancel
  /// was pending.
  case neverRanCanceled
  /// As `neverRanCanceled`, with only the spec's expiry pending.
  case neverRanExpired
  /// The node of an outcome-unknown job's attempt, never told to start it, refused it late: it never ran, and
  /// nothing was pending.
  case lateRefusal
  /// As `lateRefusal`, with a cancel pending.
  case lateRefusalCanceled
  /// As `lateRefusal`, with the spec expired.
  case lateRefusalExpired
  /// The node of a running attempt, told to start it, refused it once the spec had expired: it never began it, and
  /// the job ends, canceled if a cancel is pending.
  case refusedAfterExpiry
}

/// Whether a job hit by an infrastructure failure may run again.
enum RetryDecision: Equatable {
  case allowed
  case exhausted
  /// The spec expires before the back-off ends; a worker would refuse it.
  case expiresFirst
}

struct Transition: Equatable {
  let to: JobState
  let reason: TransitionReason
  /// Counted against the infrastructure retry limit.
  var countsAsRetry = false
}

/// The job state machine, in one place (docs/spec/job-queue.md, "Transitions"). Nil means the event does not
/// apply in that state.
func transition(
  from state: JobState, on event: QueueEvent, retrySafety: RetrySafety, retry: RetryDecision
) -> Transition? {
  let sideEffects = retrySafety == .sideEffects
  switch (state, event) {
  case (.queued, .offered): return Transition(to: .assigned, reason: .offered)
  case (.queued, .submitterNotActive): return Transition(to: .canceled, reason: .submitterNotActive)
  case (.queued, .specExpired), (.assigned, .specExpired):
    return Transition(to: .expired, reason: .specExpired)
  case (.queued, .cancel), (.assigned, .cancel):
    return Transition(to: .canceled, reason: .canceledBySubmitter)
  case (.assigned, .started): return Transition(to: .running, reason: .started)
  case (.assigned, .startedByHeartbeat): return Transition(to: .running, reason: .startedByHeartbeat)
  case (.assigned, .nodeLost) where sideEffects:
    // A held offer: whether its node ran it unacknowledged is unknown.
    return Transition(to: .outcomeUnknown, reason: .nodeLost)
  case (.assigned, .offerAbandoned(let reason))
  where [.offerTimedOut, .nodeSuspect, .startNotPermitted, .overCapacity, .clockRefused, .clockOffset]
    .contains(
      reason):
    return Transition(to: .queued, reason: reason)
  case (.assigned, .refused): return Transition(to: .queued, reason: .refusedByWorker)
  // A held side-effects offer gets no definite outcome until its node answers (docs/spec/job-queue.md).
  case (.assigned, .cancelWhileHeld) where sideEffects,
    (.cancelRequested, .cancelWhileHeld) where sideEffects:
    return Transition(to: .cancelRequested, reason: .cancelRequested)
  case (.assigned, .stoppedAfterExpiry) where sideEffects:
    return Transition(to: .cancelRequested, reason: .specExpired)
  case (.cancelRequested, .neverRanCanceled) where sideEffects:
    return Transition(to: .canceled, reason: .canceledBySubmitter)
  case (.cancelRequested, .neverRanExpired) where sideEffects:
    return Transition(to: .expired, reason: .specExpired)
  // A newer cancel replaces the one held: the job keeps waiting for its node.
  case (.running, .cancel), (.cancelRequested, .cancel):
    return Transition(to: .cancelRequested, reason: .cancelRequested)
  case (.running, .result(.succeeded)), (.cancelRequested, .result(.succeeded)):
    return Transition(to: .succeeded, reason: .succeeded)
  case (.running, .result(.failed)), (.cancelRequested, .result(.failed)):
    return Transition(to: .failed, reason: .jobFailed)
  case (.running, .result(.canceled)):
    return Transition(to: sideEffects ? .outcomeUnknown : .canceled, reason: .canceledByWorker)
  case (.cancelRequested, .result(.canceled)):
    return Transition(to: sideEffects ? .outcomeUnknown : .canceled, reason: .canceledBySubmitter)
  case (.running, .result(.infrastructureFailure)), (.running, .nodeLost), (.running, .runtimeExceeded):
    let cause = infrastructureCause(of: event)
    if sideEffects { return Transition(to: .outcomeUnknown, reason: cause) }
    switch retry {
    case .allowed: return Transition(to: .queued, reason: cause, countsAsRetry: true)
    case .exhausted: return Transition(to: .failed, reason: .retriesExhausted)
    case .expiresFirst: return Transition(to: .failed, reason: .expiredBeforeRetry)
    }
  case (.cancelRequested, .result(.infrastructureFailure)), (.cancelRequested, .nodeLost),
    (.cancelRequested, .runtimeExceeded):
    // The submitter wanted it stopped: never retried.
    return Transition(to: sideEffects ? .outcomeUnknown : .canceled, reason: infrastructureCause(of: event))
  case (.outcomeUnknown, .lateResult(.succeeded)): return Transition(to: .succeeded, reason: .lateResult)
  case (.outcomeUnknown, .lateResult(.failed)): return Transition(to: .failed, reason: .lateResult)
  case (.outcomeUnknown, .lateResult(.canceled)): return Transition(to: .canceled, reason: .lateResult)
  // It never ran: safe to run again, and not a retry, since nothing failed.
  case (.outcomeUnknown, .lateRefusal) where sideEffects: return Transition(to: .queued, reason: .lateRefusal)
  case (.outcomeUnknown, .lateRefusalCanceled) where sideEffects:
    return Transition(to: .canceled, reason: .lateRefusal)
  case (.outcomeUnknown, .lateRefusalExpired) where sideEffects:
    return Transition(to: .expired, reason: .lateRefusal)
  case (.running, .refusedAfterExpiry): return Transition(to: .expired, reason: .refusedByWorker)
  case (.cancelRequested, .refusedAfterExpiry): return Transition(to: .canceled, reason: .canceledBySubmitter)
  default:
    return nil
  }
}

private func infrastructureCause(of event: QueueEvent) -> TransitionReason {
  switch event {
  case .nodeLost: .nodeLost
  case .runtimeExceeded: .runtimeExceeded
  default: .infrastructureFailure
  }
}
