import CerebryteJobs
import Testing

@testable import CerebryteQueue

/// The transition table of docs/spec/job-queue.md, written out independently of the state machine.
private let events: [(String, QueueEvent)] = [
  ("offered", .offered), ("spec_expired", .specExpired), ("cancel", .cancel),
  ("submitter_not_active", .submitterNotActive), ("started", .started),
  ("offer_timed_out", .offerAbandoned(.offerTimedOut)), ("node_suspect", .offerAbandoned(.nodeSuspect)),
  ("start_not_permitted", .offerAbandoned(.startNotPermitted)),
  ("over_capacity", .offerAbandoned(.overCapacity)),
  ("refused", .refused), ("result_succeeded", .result(.succeeded)), ("result_failed", .result(.failed)),
  ("result_canceled", .result(.canceled)),
  ("result_infrastructure_failure", .result(.infrastructureFailure)),
  ("node_lost", .nodeLost), ("started_by_heartbeat", .startedByHeartbeat),
  ("late_succeeded", .lateResult(.succeeded)), ("late_failed", .lateResult(.failed)),
  ("late_canceled", .lateResult(.canceled)),
  ("late_infrastructure_failure", .lateResult(.infrastructureFailure)),
  ("late_refused", .lateResult(.refused)), ("runtime_exceeded", .runtimeExceeded),
  ("cancel_while_held", .cancelWhileHeld), ("stopped_after_expiry", .stoppedAfterExpiry),
  ("never_ran_canceled", .neverRanCanceled), ("never_ran_expired", .neverRanExpired),
  ("late_refusal", .lateRefusal), ("late_refusal_canceled", .lateRefusalCanceled),
  ("late_refusal_expired", .lateRefusalExpired), ("refused_after_expiry", .refusedAfterExpiry),
]

/// "state event" -> "to reason" for an idempotent job whose retry is allowed; absent pairs do not apply.
private let table: [String: String] = [
  "queued offered": "assigned offered",
  "queued spec_expired": "expired spec_expired",
  "queued cancel": "canceled canceled_by_submitter",
  "queued submitter_not_active": "canceled submitter_not_active",
  "assigned spec_expired": "expired spec_expired",
  "assigned cancel": "canceled canceled_by_submitter",
  "assigned started": "running started",
  "assigned started_by_heartbeat": "running started_by_heartbeat",
  "assigned offer_timed_out": "queued offer_timed_out",
  "assigned node_suspect": "queued node_suspect",
  "assigned start_not_permitted": "queued start_not_permitted",
  "assigned over_capacity": "queued over_capacity",
  "assigned refused": "queued refused_by_worker",
  "running cancel": "cancel_requested cancel_requested",
  "running result_succeeded": "succeeded succeeded",
  "running result_failed": "failed job_failed",
  "running result_canceled": "canceled canceled_by_worker",
  "running result_infrastructure_failure": "queued infrastructure_failure",
  "running node_lost": "queued node_lost",
  "running runtime_exceeded": "queued runtime_exceeded",
  "running refused_after_expiry": "expired refused_by_worker",
  "cancel_requested refused_after_expiry": "canceled canceled_by_submitter",
  "cancel_requested cancel": "cancel_requested cancel_requested",
  "cancel_requested result_succeeded": "succeeded succeeded",
  "cancel_requested result_failed": "failed job_failed",
  "cancel_requested result_canceled": "canceled canceled_by_submitter",
  "cancel_requested result_infrastructure_failure": "canceled infrastructure_failure",
  "cancel_requested node_lost": "canceled node_lost",
  "cancel_requested runtime_exceeded": "canceled runtime_exceeded",
  "outcome_unknown late_succeeded": "succeeded late_result",
  "outcome_unknown late_failed": "failed late_result",
  "outcome_unknown late_canceled": "canceled late_result",
]

@Test(.timeLimit(.minutes(1))) func everyStateAndEventPairMatchesTheTable() {
  for state in JobState.allCases {
    for (name, event) in events {
      let next = transition(from: state, on: event, retrySafety: .idempotent, retry: .allowed)
      let actual = next.map { "\($0.to.rawValue) \($0.reason.rawValue)" }
      #expect(actual == table["\(state.rawValue) \(name)"], "\(state.rawValue) on \(name)")
    }
  }
}

@Test(.timeLimit(.minutes(1))) func terminalStatesAcceptNoEventAndOutcomeUnknownOnlyALateResult() {
  for state in JobState.allCases where state.isTerminal || state == .outcomeUnknown {
    for (name, event) in events where state.isTerminal || !name.hasPrefix("late_") {
      #expect(transition(from: state, on: event, retrySafety: .idempotent, retry: .allowed) == nil)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func onlyInfrastructureCausesCountAsRetries() {
  for state in JobState.allCases {
    for (_, event) in events {
      guard let next = transition(from: state, on: event, retrySafety: .idempotent, retry: .allowed),
        next.countsAsRetry
      else { continue }
      #expect(state == .running)
      #expect([.nodeLost, .result(.infrastructureFailure), .runtimeExceeded].contains(event))
    }
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (QueueEvent.result(.infrastructureFailure), TransitionReason.infrastructureFailure),
    (.nodeLost, .nodeLost), (.runtimeExceeded, .runtimeExceeded),
  ])
func infrastructureFailuresFollowRetrySafety(event: QueueEvent, cause: TransitionReason) {
  #expect(
    transition(from: .running, on: event, retrySafety: .sideEffects, retry: .allowed)
      == Transition(to: .outcomeUnknown, reason: cause))
  for safety in [RetrySafety.idempotent, .checkpointed] {
    #expect(
      transition(from: .running, on: event, retrySafety: safety, retry: .allowed)
        == Transition(to: .queued, reason: cause, countsAsRetry: true))
    #expect(
      transition(from: .running, on: event, retrySafety: safety, retry: .exhausted)
        == Transition(to: .failed, reason: .retriesExhausted))
    #expect(
      transition(from: .running, on: event, retrySafety: safety, retry: .expiresFirst)
        == Transition(to: .failed, reason: .expiredBeforeRetry))
  }
}

@Test(.timeLimit(.minutes(1))) func cancelingARunningSideEffectsJobLeavesItsOutcomeUnknown() {
  for event in [QueueEvent.result(.canceled), .result(.infrastructureFailure), .nodeLost, .runtimeExceeded] {
    #expect(
      transition(from: .cancelRequested, on: event, retrySafety: .sideEffects, retry: .allowed)?.to
        == .outcomeUnknown)
  }
  #expect(
    transition(from: .running, on: .result(.canceled), retrySafety: .sideEffects, retry: .allowed)?.to
      == .outcomeUnknown)
  #expect(
    transition(from: .cancelRequested, on: .result(.succeeded), retrySafety: .sideEffects, retry: .allowed)?
      .to == .succeeded)
}

@Test(.timeLimit(.minutes(1))) func refusedIsNeverAResultAfterStart() {
  for state in JobState.allCases {
    #expect(transition(from: state, on: .result(.refused), retrySafety: .idempotent, retry: .allowed) == nil)
  }
}

/// An unacknowledged side-effects offer is held, not requeued, until its node answers or is lost
/// (docs/spec/job-queue.md, "Offers that lapse").
@Test(.timeLimit(.minutes(1))) func aSideEffectsOfferWhoseNodeIsLostLeavesItsOutcomeUnknown() {
  #expect(
    transition(from: .assigned, on: .nodeLost, retrySafety: .sideEffects, retry: .allowed)
      == Transition(to: .outcomeUnknown, reason: .nodeLost))
  for safety in [RetrySafety.idempotent, .checkpointed] {
    #expect(transition(from: .assigned, on: .nodeLost, retrySafety: safety, retry: .allowed) == nil)
  }
}

/// A held side-effects offer gets no definite outcome until its node answers (docs/spec/job-queue.md, "Offers
/// that lapse"); only side-effects offers are ever held.
@Test(.timeLimit(.minutes(1))) func aHeldOffersCancelAndExpiryWaitForItsNode() {
  let held: [(JobState, QueueEvent, Transition)] = [
    (.assigned, .cancelWhileHeld, Transition(to: .cancelRequested, reason: .cancelRequested)),
    (.cancelRequested, .cancelWhileHeld, Transition(to: .cancelRequested, reason: .cancelRequested)),
    (.assigned, .stoppedAfterExpiry, Transition(to: .cancelRequested, reason: .specExpired)),
    (.cancelRequested, .neverRanCanceled, Transition(to: .canceled, reason: .canceledBySubmitter)),
    (.cancelRequested, .neverRanExpired, Transition(to: .expired, reason: .specExpired)),
  ]
  for (state, event, expected) in held {
    #expect(transition(from: state, on: event, retrySafety: .sideEffects, retry: .allowed) == expected)
    for safety in [RetrySafety.idempotent, .checkpointed] {
      #expect(transition(from: state, on: event, retrySafety: safety, retry: .allowed) == nil)
    }
  }
}

/// A node told to start an attempt it never began refuses it once the spec has expired: it never ran, so the job
/// expires, or is canceled with a cancel pending, whatever its retry safety (docs/spec/job-queue.md, "Late
/// refusal").
@Test(.timeLimit(.minutes(1))) func aRefusalAfterTheSpecExpiredEndsARunningJob() {
  for safety in RetrySafety.allCases {
    #expect(
      transition(from: .running, on: .refusedAfterExpiry, retrySafety: safety, retry: .allowed)
        == Transition(to: .expired, reason: .refusedByWorker))
    #expect(
      transition(from: .cancelRequested, on: .refusedAfterExpiry, retrySafety: safety, retry: .allowed)
        == Transition(to: .canceled, reason: .canceledBySubmitter))
  }
}

/// The node of an outcome-unknown job's attempt, never told to start it, says it never ran it: taken on its
/// signed word, and never counted as a retry (docs/spec/job-queue.md, "Offers that lapse").
@Test(.timeLimit(.minutes(1))) func aLateRefusalResolvesAnOutcomeUnknownJobByWhatWasPending() {
  let refusals: [(QueueEvent, Transition)] = [
    (.lateRefusal, Transition(to: .queued, reason: .lateRefusal)),
    (.lateRefusalCanceled, Transition(to: .canceled, reason: .lateRefusal)),
    (.lateRefusalExpired, Transition(to: .expired, reason: .lateRefusal)),
  ]
  for (event, expected) in refusals {
    #expect(
      transition(from: .outcomeUnknown, on: event, retrySafety: .sideEffects, retry: .allowed) == expected)
    for state in JobState.allCases where state != .outcomeUnknown {
      #expect(transition(from: state, on: event, retrySafety: .sideEffects, retry: .allowed) == nil)
    }
    for safety in [RetrySafety.idempotent, .checkpointed] {
      #expect(transition(from: .outcomeUnknown, on: event, retrySafety: safety, retry: .allowed) == nil)
    }
  }
}
