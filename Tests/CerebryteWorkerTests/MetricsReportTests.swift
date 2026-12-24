import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

// The worker's reports to the coordinator (docs/spec/worker.md, "Metrics reports"): its totals since it started,
// signed as `node-metrics`, every interval, on a task of their own. Nothing is queued: a report that does not get
// through is followed by a complete one.

extension EngineSetup {
  func nextReport() async throws -> ScriptedRequest {
    try await transport.next { if case .reportMetrics = $0 { true } else { false } }
  }

  /// Runs one report round, answering its first send with `answer`, and returns what was sent.
  func reportRound(_ engine: WorkerEngine, answer: CoordinatorAnswer = .accepted) async throws
    -> ScriptedRequest
  {
    let round = Task { try await engine.reportMetrics() }
    let sent = try await nextReport()
    sent.answer(answer)
    try await value(of: round)
    return sent
  }
}

extension ScriptedRequest {
  var report: NodeMetricsBody {
    get throws { try StrictJSONBody.decode(NodeMetricsBody.self, from: try object.body) }
  }
}

extension NodeMetricsBody {
  func value(_ name: String, _ labels: [String: String] = [:]) -> Int64? {
    samples.first { $0.name == name && $0.labels == labels }?.value
  }
}

private let admitted = ["result": "admitted", "reason": "none"]

/// A report holds the worker's totals since it started, under the start it names, its sequence counting from 1: a
/// later report holds the earlier counts and what came since.
@Test(.timeLimit(.minutes(1))) func aReportCarriesTheTotalsSinceTheWorkerStarted() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  #expect(try await engine.admit(try setup.fleet.offer(try setup.fleet.diagnosticSpec())) == .admitted)
  setup.fleet.clock.advance(by: 60)
  let first = try await setup.reportRound(engine)
  let header = try first.object.header
  #expect(header.objectType == .nodeMetrics)
  #expect(header.signer == .rosterKey(Fleet.mac))
  #expect(header.audience == "coordinator")
  #expect(header.expiresAt - header.issuedAt == 120)
  let body = try first.report
  #expect(body.startedAt == Fleet.start)
  #expect(body.sequence == 1)
  #expect(body.collectedAt == Fleet.start + 60)
  #expect(body.value("worker_offers_total", admitted) == 1)
  #expect(body.value("worker_capacity_memory_bytes") == setup.capacity.memoryBytes)
  let reported = Set(MetricCatalog.reported.map(\.name))
  #expect(body.samples.allSatisfy { reported.contains($0.name) && $0.labels["node"] == nil })

  #expect(try await engine.admit(try setup.fleet.offer(try setup.fleet.diagnosticSpec())) == .admitted)
  let second = try await setup.reportRound(engine).report
  #expect(second.startedAt == Fleet.start)
  #expect(second.sequence == 2)
  // One run id for the run, and another for the next start.
  #expect(second.runID == body.runID)
  #expect(throws: Never.self) { try body.validated(issuedAt: header.issuedAt) }
  let restarted = try await setup.readyEngine()
  #expect(try await setup.reportRound(restarted).report.runID != body.runID)
  #expect(second.value("worker_offers_total", admitted) == 2)
}

/// A report held back for a roster past the bound is followed by a new one after the back-off, which settles the
/// round once accepted.
@Test(.timeLimit(.minutes(1))) func aReportHeldBackIsFollowedByANewOne() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let round = Task { try await engine.reportMetrics() }
  let first = try await setup.nextReport()
  first.answer(.heldBack)
  try await setup.advanceSleeper(by: .seconds(1))
  let second = try await setup.nextReport()
  #expect(try second.report.sequence == 2)
  second.answer(.accepted)
  try await value(of: round)
}

/// A report that gets no answer is not kept: after the back-off a new one goes, with the totals counted meanwhile.
@Test(.timeLimit(.minutes(1))) func anUnansweredReportIsFollowedByACompleteOne() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let round = Task { try await engine.reportMetrics() }
  let first = try await setup.nextReport()
  first.answer(.unreachable)
  #expect(try await engine.admit(try setup.fleet.offer(try setup.fleet.diagnosticSpec())) == .admitted)
  try await setup.advanceSleeper(by: .seconds(1))
  let second = try await setup.nextReport()
  #expect(second.request.object != first.request.object)
  #expect(try second.report.sequence == 2)
  #expect(try second.report.value("worker_offers_total", admitted) == 1)
  second.answer(.accepted)
  try await value(of: round)
}

/// `roster_changed` asks for the same bytes again, as for any request, and is counted as a resend.
@Test(.timeLimit(.minutes(1))) func aReportRefusedForARosterChangeIsSentAgainUnchanged() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let round = Task { try await engine.reportMetrics() }
  let first = try await setup.nextReport()
  first.answer(.refused(CoordinatorProblem(status: 409, reason: "roster_changed")))
  try await setup.advanceSleeper(by: .seconds(1))
  let again = try await setup.nextReport()
  #expect(again.request.object == first.request.object)
  again.answer(.accepted)
  try await value(of: round)
  #expect(
    engine.metrics.series(MetricCatalog.workerRequestsResentTotal)
      == [["object_type": "node-metrics", "reason": "roster_changed"]: 1])
}

/// A report refused for good ends its round; the refusal is logged once for each reason until a report is taken,
/// and the next round sends a new report.
@Test(.timeLimit(.minutes(1))) func aRefusedReportIsLoggedOncePerReasonUntilOneIsTaken() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let denied = CoordinatorAnswer.refused(CoordinatorProblem(status: 403, reason: "permission_not_granted"))
  _ = try await setup.reportRound(engine, answer: denied)
  _ = try await setup.reportRound(engine, answer: denied)
  _ = try await setup.reportRound(
    engine, answer: .refused(CoordinatorProblem(status: 409, reason: "stale_report")))
  _ = try await setup.reportRound(engine)
  _ = try await setup.reportRound(engine, answer: denied)
  let refused = setup.log.entries("metrics_report_refused")
  #expect(refused.map(\.level) == [.warning, .warning, .warning])
  #expect(
    refused.map { $0.metadata["reason"] } == [
      "permission_not_granted", "stale_report", "permission_not_granted",
    ])
}

/// A coordinator inventing a reason for every refusal gets at most 32 of them logged, and the rest once as `other`,
/// until a report is taken: the reasons the worker remembers stay bounded.
@Test(.timeLimit(.minutes(1))) func refusalReasonsLoggedAreCappedUntilAReportIsTaken() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let invented = (0..<40).map { "invented_\($0)" }
  for reason in invented {
    _ = try await setup.reportRound(engine, answer: .refused(CoordinatorProblem(status: 409, reason: reason)))
  }
  #expect(await engine.reportRefusals.count <= WorkerEngine.maximumReportRefusalsLogged + 1)
  let logged = setup.log.entries("metrics_report_refused").map { $0.metadata["reason"].map { "\($0)" } }
  var expected = Array(invented.prefix(WorkerEngine.maximumReportRefusalsLogged))
  expected.append("other")
  #expect(logged == expected.map { Optional($0) })
  #expect(WorkerEngine.maximumReportRefusalsLogged == 32)

  _ = try await setup.reportRound(engine)
  _ = try await setup.reportRound(
    engine, answer: .refused(CoordinatorProblem(status: 409, reason: "invented_39")))
  #expect(setup.log.entries("metrics_report_refused").last?.metadata["reason"] == "invented_39")
}

/// Reports go every interval on the worker's own clock, on a task of their own: one waiting for an answer holds
/// up no heartbeat.
@Test(.timeLimit(.minutes(1))) func reportsGoEveryIntervalWithoutHoldingUpHeartbeats() async throws {
  let setup = try EngineSetup(limits: try WorkerLimits(metricsReportIntervalSeconds: 15))
  let engine = try setup.engine()
  let running = Task { try? await engine.run() }
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply(rosters: try setup.chain())))
  // The heartbeat, the claim, the watch and the report each wait for their turn.
  try await eventually { setup.clock.sleeperCount == 4 }
  #expect(!setup.transport.hasPending)
  setup.clock.advance(by: .seconds(15))
  let report = try await setup.nextReport()
  #expect(try report.report.sequence == 1)
  try await setup.transport.nextHeartbeat().answer(.heartbeat(try setup.reply()))
  try await eventually { setup.clock.sleeperCount >= 2 }
  setup.clock.advance(by: .seconds(15))
  let next = try await setup.transport.nextHeartbeat()
  // The report still waits for its answer, and no other has been sent.
  #expect(!setup.transport.hasPending { if case .reportMetrics = $0 { true } else { false } })
  running.cancel()
  next.answer(.unreachable)
  report.answer(.unreachable)
  try await value(of: Task { await running.value })
}

@Test(.timeLimit(.minutes(1))) func theReportIntervalIsHeldToItsRange() {
  let range = WorkerLimits.metricsReportIntervalRange
  #expect(range == 15...600)
  #expect(WorkerLimits.standard.metricsReportIntervalSeconds == 60)
  for value in [range.lowerBound, range.upperBound] {
    #expect((try? WorkerLimits(metricsReportIntervalSeconds: value))?.metricsReportIntervalSeconds == value)
  }
  for value in [0, range.lowerBound - 1, range.upperBound + 1] {
    #expect(
      throws: WorkerLimitError(name: "metrics_report_interval_seconds", value: value, allowed: range)
    ) { try WorkerLimits(metricsReportIntervalSeconds: value) }
  }
}

/// A worker with more series than a report holds sends what fits, at most 512 samples within the encoded budget,
/// and says so once: the coordinator would refuse a larger report whole.
@Test(.timeLimit(.minutes(1))) func aReportHoldsWhatFitsAndSaysSoOnce() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  for objectType in ObjectTypeLabel.allCases {
    for reason in Reason.allCases.prefix(30) {
      engine.metrics.increment(
        MetricCatalog.workerVerificationFailuresTotal, labels: [LabelValue(objectType), LabelValue(reason)])
    }
  }
  let first = try await setup.reportRound(engine)
  let sent = try first.report
  #expect((400...NodeMetricsBody.maximumSamples).contains(sent.samples.count))
  #expect(try first.object.body.count <= NodeMetricsBody.maximumEncodedCount)
  // The next sample would not have fitted.
  var larger = sent
  larger.samples = Array(
    WorkerEngine.reportedSamples(of: engine.metrics.snapshot(collectedAt: 0)).prefix(sent.samples.count + 1))
  #expect(try JSONEncoder().encode(larger).count > NodeMetricsBody.maximumEncodedCount)
  #expect(first.request.object.count <= 64 << 10)
  _ = try await setup.reportRound(engine)
  #expect(setup.log.entries("metrics_report_trimmed").count == 1)
}

/// A value past 2^53 - 1, which JSON does not carry exactly, is left out of a report rather than cost it the
/// coordinator's refusal; the largest exact one is sent.
@Test(.timeLimit(.minutes(1))) func aValuePastTheExactIntegersIsLeftOutOfAReport() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  engine.metrics.set(MetricCatalog.workerSwapUsedBytes, to: 9_007_199_254_740_992)
  let past = try await setup.reportRound(engine)
  #expect(try past.report.value("worker_swap_used_bytes") == nil)
  #expect(throws: Never.self) { try past.report.validated(issuedAt: try past.object.header.issuedAt) }
  engine.metrics.set(MetricCatalog.workerSwapUsedBytes, to: 9_007_199_254_740_991)
  #expect(try await setup.reportRound(engine).report.value("worker_swap_used_bytes") == 9_007_199_254_740_991)
}
