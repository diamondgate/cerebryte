import CerebryteAPI
import CerebryteClient
import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Testing

@testable import cerebryte

/// Runs `body` with the client the scene's state directory holds, against the coordinator at `coordinator`.
private func operating<Value: Sendable>(
  _ scene: CommandScene, at coordinator: String, _ body: (Invocation) async throws(Failure) -> Value
) async throws -> Value {
  let options = try GlobalOptions.parse(
    ["--state-directory", scene.state.path, "--coordinator", coordinator])
  return try await Invocation.run(
    options, in: scene.environment(TestTerminal()), logger: scene.log.logger, body)
}

@Test(.timeLimit(.minutes(1)))
func submitDiagnosticReturnsTheJob() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let submitted = try await operating(scene, at: coordinator) { (invocation) async throws(Failure) in
      try await invocation.submitDiagnostic(DiagnosticSpec())
    }
    #expect(submitted.state == .queued)
    #expect(submitted.sealedTo == [Fleet.mac])
    #expect(submitted.leftOut.map(\.node) == ["linux-1", "mac-2", "vault-1"])
    #expect(submitted.leftOut.allSatisfy { $0.reason == "no_valid_prekey" })
    #expect(submitted.refused.isEmpty)
    let held = try await scene.queue.job(submitted.jobID, for: CommandScene.client)
    #expect(held.jobID == submitted.jobID)
  }
}

/// The spec's ranges are the job's own: one past either end of a range is refused, so nothing is sent, and neither
/// end is.
@Test(.timeLimit(.minutes(1)))
func diagnosticSpecRangesAreThoseAJobIsRefusedOutside() async throws {
  let scene = try await CommandScene()
  let ranges: [(WritableKeyPath<DiagnosticSpec, Int64> & Sendable, ClosedRange<Int64>)] = [
    (\.runSeconds, DiagnosticSpec.runSecondsRange),
    (\.exitCode, DiagnosticSpec.exitCodeRange),
    (\.maxRuntimeSeconds, DiagnosticSpec.maxRuntimeSecondsRange),
    (\.memoryBytes, DiagnosticSpec.memoryBytesRange),
  ]
  @Sendable func spec(
    _ field: WritableKeyPath<DiagnosticSpec, Int64> & Sendable, _ value: Int64
  ) -> DiagnosticSpec {
    var spec = DiagnosticSpec()
    spec[keyPath: field] = value
    return spec
  }
  try await serving(scene) { coordinator in
    /// The token the submission of `spec` is refused with, or nil when it is accepted.
    func refusal(_ spec: DiagnosticSpec) async throws -> String? {
      do {
        _ = try await operating(scene, at: coordinator) { (invocation) async throws(Failure) in
          try await invocation.submitDiagnostic(spec)
        }
        return nil
      } catch let failure as Failure {
        return failure.token
      }
    }
    for (field, range) in ranges {
      for value in [range.lowerBound - 1, range.upperBound + 1] {
        #expect(try await refusal(spec(field, value)) == "usage", "\(value) in \(range)")
      }
    }
    let jobs = try await operating(scene, at: coordinator) { (invocation) async throws(Failure) in
      try await invocation.jobPage(state: nil, band: nil, limit: nil, cursor: nil)
    }
    #expect(jobs.jobs.isEmpty)
    // An end may still be refused for want of a node to run it, but not as a job no worker would take.
    for (field, range) in ranges {
      for value in [range.lowerBound, range.upperBound] {
        #expect(try await refusal(spec(field, value)) != "usage", "\(value) in \(range)")
      }
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelReturnsTheCancelledJob() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let (submitted, cancelled) = try await operating(scene, at: coordinator) {
      (invocation) async throws(Failure) in
      let submitted = try await invocation.submitDiagnostic(DiagnosticSpec())
      return (submitted, try await invocation.cancel(jobID: submitted.jobID))
    }
    #expect(cancelled.job_id == submitted.jobID)
    #expect(cancelled.state == .cancelled)
  }
}

@Test(.timeLimit(.minutes(1)))
func judgedJobIsVerifiedAfterTheWorkerReports() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let submitted = try await operating(scene, at: coordinator) { (invocation) async throws(Failure) in
      try await invocation.submitDiagnostic(DiagnosticSpec())
    }
    let queued = try await operating(scene, at: coordinator) { (invocation) async throws(Failure) in
      try await invocation.judgedJob(submitted.jobID)
    }
    #expect(queued.job.state == .queued)
    #expect(queued.judgment == nil)

    try await scene.work()
    let judged = try await operating(scene, at: coordinator) { (invocation) async throws(Failure) in
      try await invocation.judgedJob(submitted.jobID)
    }
    #expect(judged.job.state == .succeeded)
    #expect(judged.judgment?.rosterRefreshFailure == nil)
    guard case .verified(_, let node) = judged.judgment?.verdict else {
      Issue.record("not verified: \(String(describing: judged.judgment?.verdict))")
      return
    }
    #expect(node == Fleet.mac)
  }
}

@Test(.timeLimit(.minutes(1)))
func nodeReportVerifiesAgainstTheRoster() async throws {
  let scene = try await CommandScene()
  try await scene.queue.reportNodeMetrics(
    try scene.fleet.nodeMetrics(
      sequence: 2, samples: [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)]))
  try await serving(scene) { coordinator in
    let (verified, unchecked) = try await operating(scene, at: coordinator) {
      (invocation) async throws(Failure) in
      (
        try await invocation.nodeReport(Fleet.mac, verifying: true),
        try await invocation.nodeReport(Fleet.mac, verifying: false)
      )
    }
    #expect(verified.verified)
    #expect(verified.body.sequence == 2)
    #expect(verified.signedAt == Fleet.start)
    #expect(!unchecked.verified)
    #expect(unchecked.body.sequence == 2)
  }
}

@Test(.timeLimit(.minutes(1)))
func fleetReadsReturnTheirValues() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let (policy, snapshot) = try await operating(scene, at: coordinator) {
      (invocation) async throws(Failure) in
      (try await invocation.schedulingTuning(), try await invocation.metricsSnapshot())
    }
    #expect(policy.tuning == nil)
    #expect(policy.roster_version == 3)
    #expect(!snapshot.families.isEmpty)
  }
}
