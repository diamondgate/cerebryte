import CerebryteAPI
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
          ended_at: attempt.endedAt, end_reason: attempt.endReason?.rawValue)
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

extension Components.Schemas.StopInstruction {
  init(_ stop: StopInstruction) throws(APIProblem) {
    self.init(
      job_id: stop.jobID, attempt: stop.attempt, reason: try outgoing(stop.reason),
      cancel_object: stop.cancelObject.map { Base64EncodedData($0) })
  }
}
