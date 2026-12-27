import CerebryteAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import OpenAPIRuntime

/// Converts between the queue's enums and the generated ones, which share raw values.
func converted<Target: RawRepresentable>(
  _ value: some RawRepresentable<String>
) throws(QueueRejection) -> Target where Target.RawValue == String {
  guard let target = Target(rawValue: value.rawValue) else {
    throw .invalidQuery("unknown value \(value.rawValue)")
  }
  return target
}

/// For values going out: a mismatch is a build defect, not the client's.
private func outgoing<Target: RawRepresentable>(
  _ value: some RawRepresentable<String>
) throws(APIProblem) -> Target where Target.RawValue == String {
  guard let target = Target(rawValue: value.rawValue) else { throw .unrepresentable }
  return target
}

extension Components.Schemas.Job {
  init(_ job: JobRecord) throws(APIProblem) {
    self.init(
      job_id: job.jobID, state: try outgoing(job.state), state_reason: job.stateReason.rawValue,
      job_class: job.jobClass, band: try outgoing(job.band), node_labels: job.nodeLabels,
      resources: .init(
        memory_bytes: job.resources.memoryBytes, cpu_millis: job.resources.cpuMillis,
        gpus: job.resources.gpus,
        macos_vm_slots: job.resources.macosVMSlots),
      retry_safety: try outgoing(job.retrySafety), max_runtime_seconds: job.maxRuntimeSeconds,
      submitter: job.submitter, issued_at: job.issuedAt, expires_at: job.expiresAt,
      submitted_at: job.submittedAt,
      not_before: job.notBefore, infrastructure_retries: job.infrastructureRetries,
      attempts: try job.attempts.map { attempt throws(APIProblem) in
        Components.Schemas.Attempt(
          number: attempt.number, node_id: attempt.nodeID, state: try outgoing(attempt.state),
          offered_at: attempt.offeredAt, offer_expires_at: attempt.offerExpiresAt,
          started_at: attempt.startedAt,
          ended_at: attempt.endedAt, end_reason: attempt.endReason?.rawValue, settles_by: attempt.settlesBy)
      },
      history: try job.history.map { entry throws(APIProblem) in
        Components.Schemas.JobEvent(
          sequence: entry.sequence, at: entry.at,
          from_state: try entry.fromState.map { state throws(APIProblem) in try outgoing(state) },
          to_state: try outgoing(entry.toState), attempt: entry.attempt, node_id: entry.nodeID,
          reason: entry.reason.rawValue)
      },
      result_object: job.resultObject.map { Base64EncodedData($0) })
  }
}

extension Components.Schemas.AttemptReply {
  init(_ reply: AttemptReply) throws(APIProblem) {
    let status: Components.Schemas.AttemptStatus
    var reason: Components.Schemas.StopReason?
    var cancelObject: Base64EncodedData?
    switch reply.status {
    case .started: status = .started
    case .withdrawn: status = .withdrawn
    case .stop(let stopReason, let cancel):
      status = .stop
      reason = try outgoing(stopReason)
      cancelObject = cancel.map { Base64EncodedData($0) }
    }
    self.init(
      job_id: reply.jobID, attempt: reply.attempt, status: status, reason: reason, cancel_object: cancelObject
    )
  }
}

extension Components.Schemas.SchedulingPolicy {
  init(_ state: SchedulingState) {
    let policy = state.effective
    self.init(
      roster_version: Int64(clamping: state.rosterVersion), bounds: state.bounds.map(Self.bounds),
      tuning: state.tuning.map {
        .init(
          content_hash: Base64EncodedData($0.contentHash), signer: $0.signer, applied_at: $0.appliedAt,
          object: Base64EncodedData($0.object))
      },
      effective: .init(
        offer_timeout_seconds: policy.offerTimeout, maximum_claim_wait_seconds: policy.maximumClaimWait,
        sweep_interval_seconds: policy.sweepInterval, node_suspect_after_seconds: policy.nodeSuspectAfter,
        node_lost_after_seconds: policy.nodeLostAfter, runtime_grace_seconds: policy.runtimeGrace,
        queued_limit: policy.queuedLimit, live_attempt_limit: policy.liveAttemptLimit,
        waiting_claims_per_node: policy.waitingClaimsPerNode,
        unstarted_offers_per_node: policy.unstartedOffersPerNode,
        abandoned_offers_before_exclusion: policy.abandonedOffersBeforeExclusion,
        retry_backoff_seconds: policy.retryBackoff))
  }

  private static func bounds(_ bounds: SchedulingBounds) -> Components.Schemas.SchedulingBounds {
    func bound(_ bound: TuningBound?) -> Components.Schemas.TuningBound? {
      bound.map { .init(min: $0.min, max: $0.max) }
    }
    return .init(
      offer_timeout_seconds: bound(bounds.offerTimeoutSeconds),
      maximum_claim_wait_seconds: bound(bounds.maximumClaimWaitSeconds),
      sweep_interval_seconds: bound(bounds.sweepIntervalSeconds),
      node_suspect_after_seconds: bound(bounds.nodeSuspectAfterSeconds),
      node_lost_after_seconds: bound(bounds.nodeLostAfterSeconds),
      runtime_grace_seconds: bound(bounds.runtimeGraceSeconds), queued_limit: bound(bounds.queuedLimit),
      live_attempt_limit: bound(bounds.liveAttemptLimit),
      waiting_claims_per_node: bound(bounds.waitingClaimsPerNode),
      unstarted_offers_per_node: bound(bounds.unstartedOffersPerNode),
      abandoned_offers_before_exclusion: bound(bounds.abandonedOffersBeforeExclusion),
      retry_backoff_seconds: bounds.retryBackoffSeconds.map {
        .init(min: $0.min, max: $0.max, max_steps: $0.maxSteps)
      })
  }
}

extension Components.Schemas.RosterState {
  init(_ state: RosterState) {
    self.init(
      version: Int64(clamping: state.version), content_hash: state.contentHash.lowercaseHex,
      epoch: Int64(clamping: state.epoch), development: state.development,
      checkpoint_issued_at: state.checkpointIssuedAt)
  }
}

extension Components.Schemas.MetricsSnapshot {
  init(_ snapshot: MetricsSnapshot) throws(APIProblem) {
    let process = snapshot.process
    self.init(
      process: .init(
        role: try outgoing(process.role), node_id: process.nodeID, version: process.version,
        started_at: process.startedAt, collected_at: process.collectedAt),
      families: try snapshot.families.map(Components.Schemas.MetricFamily.init),
      nodes: try snapshot.nodes?.map(Components.Schemas.NodeReport.init))
  }
}

extension Components.Schemas.NodeReport {
  init(_ report: MetricsSnapshot.NodeReport) throws(APIProblem) {
    self.init(
      node_id: report.nodeID, started_at: report.startedAt, sequence: report.sequence,
      received_at: report.receivedAt, stale: report.stale,
      families: try report.families.map(Components.Schemas.MetricFamily.init))
  }
}

extension Components.Schemas.MetricFamily {
  init(_ family: MetricsSnapshot.Family) throws(APIProblem) {
    var unit: unitPayload?
    if let named = family.unit {
      guard let known = unitPayload(rawValue: named) else { throw .unrepresentable }
      unit = known
    }
    self.init(
      name: family.name, _type: try outgoing(family.type), help: family.help, unit: unit,
      samples: family.samples.map { sample in
        Components.Schemas.MetricSample(
          labels: .init(additionalProperties: sample.labels), value: sample.value,
          count: sample.count.map { Int64(clamping: $0) }, sum: sample.sum)
      })
  }
}
