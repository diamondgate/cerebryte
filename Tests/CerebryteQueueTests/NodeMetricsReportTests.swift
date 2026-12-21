import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Worker reports (docs/spec/metrics.md, "Worker reports"): a node's signed `node-metrics`, checked like any node
// request, authorized by `node.heartbeat`, de-duplicated by run and sequence and kept in memory. Every field of a
// report is untrusted input: nothing it carries becomes a label value, and its size and times are bounded.

private func offers(_ count: Int64, reason: String = "none") -> NodeMetricSample {
  NodeMetricSample(
    name: "worker_offers_total",
    labels: ["result": reason == "none" ? "admitted" : "refused", "reason": reason],
    value: count)
}

private let startedLate = "started_at is at most issued_at + 120"
private let collectedOutside = "collected_at is from started_at to issued_at + 120"

private let oneRunning = NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)

extension Harness {
  @discardableResult
  func report(
    by node: String = Fleet.mac, runID: String = Fleet.metricsRunID, startedAt: Int64 = Fleet.start,
    sequence: Int64 = 1, samples: [NodeMetricSample] = [oneRunning]
  ) async throws -> Data {
    let report = try fleet.nodeMetrics(
      by: node, runID: runID, startedAt: startedAt, sequence: sequence, samples: samples)
    try await queue.reportNodeMetrics(report)
    return report
  }

  func held(_ node: String = Fleet.mac) async -> NodeMetricsReport? { await queue.heldNodeMetrics[node] }

  func reported(_ result: HandlingResult) -> Double? {
    queue.metrics.value(MetricCatalogue.nodeMetricsReportsTotal, ["result": result.rawValue])
  }
}

@Test(.timeLimit(.minutes(1))) func aNodesReportIsKeptWithItsSignedBytes() async throws {
  let harness = try Harness()
  harness.clock.advance(by: 30)
  let report = try await harness.report(sequence: 1, samples: [offers(2), oneRunning])
  let held = try #require(await harness.held())
  #expect(held.nodeID == Fleet.mac)
  #expect(held.startedAt == Fleet.start)
  #expect(held.sequence == 1)
  #expect(held.receivedAt == Fleet.start + 30)
  #expect(held.encoded == report)
  #expect(
    held.samples.map(\.family) == [MetricCatalogue.workerOffersTotal, MetricCatalogue.workerAttemptsRunning])
  #expect(harness.reported(.accepted) == 1)
  #expect(
    harness.queue.metrics.value(
      MetricCatalogue.authzDecisionsTotal,
      ["verifier": "coordinator", "permission": "node.heartbeat", "result": "allowed", "reason": "none"]) == 1
  )
}

/// Reports are totals, not deltas: one lost on the way loses no count, since the next carries it.
@Test(.timeLimit(.minutes(1))) func cumulativeTotalsSurviveALostReport() async throws {
  let harness = try Harness()
  try await harness.report(sequence: 1, samples: [offers(2)])
  // Sequence 2, with 5, never arrived.
  try await harness.report(sequence: 3, samples: [offers(7)])
  #expect(await harness.held()?.samples.map(\.value) == [7])
  #expect(await harness.held()?.sequence == 3)
}

/// Within one run of the worker, the greatest sequence is kept: an older or equal one is `stale_report` and changes
/// nothing, whatever start it names.
@Test(.timeLimit(.minutes(1))) func anOlderOrEqualReportIsStaleAndChangesNothing() async throws {
  let harness = try Harness()
  try await harness.report(sequence: 3, samples: [offers(7)])
  for sequence: Int64 in [2, 3] {
    await expectRejection(.staleReport) {
      try await harness.report(sequence: sequence, samples: [offers(99)])
    }
  }
  await expectRejection(.staleReport) {
    try await harness.report(startedAt: Fleet.start - 600, sequence: 2, samples: [offers(99)])
  }
  #expect(await harness.held()?.samples.map(\.value) == [7])
  #expect(await harness.held()?.sequence == 3)
  #expect(harness.reported(.refused) == 3)
}

/// A restarted worker counts from zero again under a new run id: its first report replaces the held one, whatever
/// its start or sequence, so a worker whose clock stepped back is not locked out.
@Test(
  .timeLimit(.minutes(1)), arguments: [Fleet.start + 600, Fleet.start, Fleet.start - 600] as [Int64])
func aNewRunsFirstReportReplacesTheHeldOne(startedAt: Int64) async throws {
  let harness = try Harness()
  try await harness.report(sequence: 40, samples: [offers(70)])
  harness.clock.advance(by: 600)
  try await harness.report(
    runID: String(repeating: "c3", count: 16), startedAt: startedAt, sequence: 1, samples: [offers(1)])
  #expect(await harness.held()?.startedAt == startedAt)
  #expect(await harness.held()?.sequence == 1)
  #expect(await harness.held()?.samples.map(\.value) == [1])
  // The new run's sequence rises from there.
  await expectRejection(.staleReport) {
    try await harness.report(runID: String(repeating: "c3", count: 16), startedAt: startedAt, sequence: 1)
  }
}

/// A report's times are bounded by its header's issued_at, so a report cannot pin its node's slot with a start or a
/// collection far ahead: started_at is at most issued_at + 120, and collected_at from started_at to the same bound.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (Fleet.start + 121, Fleet.start + 121, startedLate), (Int64.max, Int64.max, startedLate),
    (Fleet.start, Fleet.start + 121, collectedOutside), (Fleet.start, Int64.max, collectedOutside),
    (Fleet.start, Fleet.start - 1, collectedOutside),
  ] as [(Int64, Int64, String)])
func aReportTimedPastItsIssueIsRefused(startedAt: Int64, collectedAt: Int64, detail: String) async throws {
  let harness = try Harness()
  await expectRejection(.invalidBody(detail)) {
    try await harness.queue.reportNodeMetrics(
      try harness.fleet.nodeMetrics(
        startedAt: startedAt, sequence: NodeMetricSample.maximumValue, collectedAt: collectedAt,
        samples: [oneRunning]))
  }
  #expect(await harness.held() == nil)
  try await harness.queue.reportNodeMetrics(
    try harness.fleet.nodeMetrics(
      startedAt: Fleet.start + 120, collectedAt: Fleet.start + 120, samples: [oneRunning]))
  #expect(await harness.held()?.collectedAt == Fleet.start + 120)
}

/// A report replacing one of another run is counted per node, so two processes under one identity, each replacing
/// the other's report every interval, show; a node's first report, a later one of the same run and a stale one are
/// not counted.
@Test(.timeLimit(.minutes(1))) func aRunChangeIsCountedPerNode() async throws {
  let harness = try Harness()
  let changes = { (node: String) in
    harness.queue.metrics.value(MetricCatalogue.nodeMetricsRunChangesTotal, ["node": node])
  }
  try await harness.report(sequence: 1)
  try await harness.report(sequence: 2)
  try await harness.report(by: Fleet.otherMac)
  #expect(changes(Fleet.mac) == nil)
  let other = String(repeating: "c3", count: 16)
  try await harness.report(runID: other, sequence: 1)
  await expectRejection(.staleReport) { try await harness.report(runID: other, sequence: 1) }
  // The old run's genuine report, still valid, takes the slot back.
  try await harness.report(sequence: 3)
  #expect(changes(Fleet.mac) == 2)
  #expect(changes(Fleet.otherMac) == nil)
  #expect(await harness.held()?.runID == Fleet.metricsRunID)
}

/// The same object again is a replay, refused before the comparison that would call it stale.
@Test(.timeLimit(.minutes(1))) func aResentReportIsReplayed() async throws {
  let harness = try Harness()
  let report = try await harness.report(sequence: 1)
  await expectRejection(.object(.replayed)) { try await harness.queue.reportNodeMetrics(report) }
}

/// A node reports for itself alone: the signer is the node, and its report changes no other node's.
@Test(.timeLimit(.minutes(1))) func aNodeReportsOnlyForItself() async throws {
  let harness = try Harness()
  try await harness.report(by: Fleet.mac, sequence: 5, samples: [offers(5)])
  try await harness.report(by: Fleet.otherMac, sequence: 1, samples: [offers(1)])
  #expect(await harness.held(Fleet.mac)?.samples.map(\.value) == [5])
  #expect(await harness.held(Fleet.otherMac)?.samples.map(\.value) == [1])
}

/// Only a node may report; a suspended one, or one without `node.heartbeat`, is refused, and nothing is held.
@Test(.timeLimit(.minutes(1))) func aReportFromAnythingButAPermittedNodeIsRefused() async throws {
  let harness = try Harness()
  await expectRejection(.wrongIdentityKind) {
    try await harness.queue.reportNodeMetrics(try harness.fleet.nodeMetrics(by: Fleet.laptop))
  }
  try harness.changeRoster { $0.bind(Fleet.mac, toRoleWith: []) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.report() }
  try harness.changeRoster { document in document.update(Fleet.mac) { $0.status = .suspended } }
  await expectRejection(.object(.signerNotActive)) { try await harness.report(sequence: 2) }
  #expect(await harness.held() == nil)
  #expect(await harness.held(Fleet.laptop) == nil)
  #expect(harness.reported(.refused) == 3)
}

/// A sample the coordinator does not know is dropped and counted, never taken as a series: an unknown name, a
/// coordinator family, a label value outside its set, a `node` label naming another node.
@Test(.timeLimit(.minutes(1))) func samplesOutsideTheCatalogueAreDroppedAndCounted() async throws {
  let harness = try Harness()
  try await harness.report(samples: [
    offers(4),
    NodeMetricSample(name: "worker_jobs_stolen_total", labels: [:], value: 1),
    NodeMetricSample(name: "queue_jobs", labels: ["state": "queued"], value: 9),
    offers(3, reason: "job 0123456789abcdef"),
    NodeMetricSample(name: "worker_attempts_running", labels: ["node": Fleet.otherMac], value: 1),
  ])
  #expect(await harness.held()?.samples.map(\.labels) == [["result": "admitted", "reason": "none"]])
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeMetricsSamplesDroppedTotal, ["node": Fleet.mac]) == 4)
  let exported = harness.queue.metrics.snapshot(collectedAt: 0).families.flatMap(\.samples).flatMap(\.labels)
  #expect(!exported.contains { $0.value.contains("0123456789abcdef") })
}

@Test(.timeLimit(.minutes(1))) func aReportOverItsSampleLimitIsRefusedWhole() async throws {
  let harness = try Harness()
  await expectRejection(.invalidBody("samples lists at most 512")) {
    try await harness.report(samples: Array(repeating: oneRunning, count: NodeMetricsBody.maximumSamples + 1))
  }
  #expect(await harness.held() == nil)
}

/// A node that leaves the roster leaves no report behind once the sweep has run.
@Test(.timeLimit(.minutes(1))) func aNodeOffTheRosterHasItsReportDropped() async throws {
  let harness = try Harness()
  try await harness.report()
  try harness.changeRoster { document in document.identities.removeAll { $0.id == Fleet.mac } }
  try await harness.sweep(after: 1)
  #expect(await harness.held() == nil)
}

/// A node still listed but no longer active, suspended, revoked or past its expiry, loses its report and its age
/// gauge at the next sweep too, so no inactive node keeps a slot; the active ones keep theirs.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [IdentityStatus.suspended, .revoked, nil] as [IdentityStatus?])
func anInactiveNodeHasItsReportDropped(status: IdentityStatus?) async throws {
  let harness = try Harness()
  try await harness.report()
  try await harness.report(by: Fleet.otherMac)
  let age = { (node: String) in
    harness.queue.metrics.value(MetricCatalogue.nodeMetricsReportAgeSeconds, ["node": node])
  }
  try harness.changeRoster { document in
    document.update(Fleet.mac) { identity in
      if let status { identity.status = status } else { identity.expires = Fleet.start }
    }
  }
  try await harness.sweep(after: 1)
  #expect(await harness.held() == nil)
  #expect(age(Fleet.mac) == nil)
  #expect(await harness.queue.heldNodeMetrics[Fleet.otherMac] != nil)
  #expect(age(Fleet.otherMac) == 1)
}

/// A refusal after the report's signature verified names its node in the log; one before it names none, so no
/// unauthenticated request writes a line.
@Test(.timeLimit(.minutes(1))) func aRefusedReportIsNoticedOnlyOnceItsSignerIsKnown() async throws {
  let harness = try Harness()
  try await harness.report(sequence: 2)
  await expectRejection(.staleReport) { try await harness.report(sequence: 1) }
  await expectRejection(.object(.malformed)) { try await harness.queue.reportNodeMetrics(Data("junk".utf8)) }
  #expect(harness.notices.all == [.metricsReportRefused(node: Fleet.mac, reason: "stale_report")])
}

// MARK: - Caps

private func report(
  _ node: String, samples count: Int, sequence: Int64 = 1, receivedAt: Int64 = Fleet.start
) throws -> NodeMetricsReport {
  NodeMetricsReport(
    nodeID: node, runID: Fleet.metricsRunID, startedAt: Fleet.start, sequence: sequence,
    collectedAt: Fleet.start, receivedAt: receivedAt, receivedElapsed: receivedAt - Fleet.start,
    samples: Array(
      repeating: try #require(ReportedSample(name: "worker_attempts_running", labels: [:], value: 1)),
      count: count),
    encoded: Data())
}

/// At most 64 nodes' reports are held, as a family holds 64 nodes: a further node's report takes the place of the
/// one taken longest ago, so a node that stopped reporting cannot keep out one that reports. A node already held
/// keeps its place.
@Test(.timeLimit(.minutes(1))) func reportsAreHeldForAtMost64Nodes() throws {
  var held = NodeMetricsReports()
  for index in 0..<NodeMetricsReports.maximumNodes {
    let receivedAt = index == 7 ? Fleet.start - 1 : Fleet.start + Int64(index)
    #expect(held.keep(try report("node-\(index)", samples: 2, receivedAt: receivedAt)) == 0)
  }
  #expect(held.keep(try report("node-64", samples: 2, receivedAt: Fleet.start + 64)) == 0)
  #expect(held.reports["node-64"]?.samples.count == 2)
  #expect(held.reports["node-7"] == nil)
  #expect(held.reports.count == NodeMetricsReports.maximumNodes)
  #expect(held.keep(try report("node-0", samples: 3, sequence: 2, receivedAt: Fleet.start + 65)) == 0)
  #expect(held.reports["node-0"]?.samples.count == 3)
  #expect(held.reports.count == NodeMetricsReports.maximumNodes)
  // Next to go is the one taken longest ago now, node-1.
  #expect(held.keep(try report("node-65", samples: 2, receivedAt: Fleet.start + 66)) == 0)
  #expect(held.reports["node-1"] == nil)
  #expect(held.reports["node-0"] != nil)
}

/// The reports held never hold more samples than a process holds series: a report that would pass the cap keeps
/// what fits, and the rest count as dropped.
@Test(.timeLimit(.minutes(1))) func theReportsHeldHoldAtMost5000Samples() throws {
  var held = NodeMetricsReports()
  for index in 0..<9 { #expect(held.keep(try report("node-\(index)", samples: 512)) == 0) }
  #expect(held.keep(try report("node-9", samples: 512)) == 512 * 10 - MetricRegistry.maximumSeries)
  #expect(held.reports.values.map(\.samples.count).reduce(0, +) == MetricRegistry.maximumSeries)
  // A node's new report replaces its own samples, so it may use what its old one held.
  #expect(held.keep(try report("node-0", samples: 512, sequence: 2)) == 0)
}

// MARK: - Reading

/// The coordinator's snapshot lists each report it holds, its series labeled with its node; the text output
/// carries them beside the coordinator's own.
@Test(.timeLimit(.minutes(1))) func aHeldReportIsListedAndExported() async throws {
  let harness = try Harness()
  harness.clock.advance(by: 30)
  try await harness.report(sequence: 4, samples: [offers(2)])
  let snapshot = try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0)
  let node = try #require(MetricNodeID(Fleet.mac))
  let held = try #require(await harness.held())
  #expect(
    snapshot.nodes == [
      MetricsSnapshot.NodeReport(
        nodeID: Fleet.mac, startedAt: Fleet.start, sequence: 4, receivedAt: Fleet.start + 30, stale: false,
        families: MetricsSnapshot.families(of: held.samples, node: node))
    ])
  #expect(!snapshot.families.contains { $0.name == MetricCatalogue.workerOffersTotal.exportedName })
  let text = PrometheusTextEncoder.encode(harness.queue.textSnapshot(of: snapshot))
  #expect(text.contains(#"cerebryte_worker_offers_total{node="mac-1",reason="none",result="admitted"} 2"#))
  #expect(
    PrometheusTextEncoder.encode(harness.queue.scrapeSnapshot(collectedAt: 0)).contains("node=\"mac-1\""))
}

/// Past the stale bound, measured from when the coordinator took the report, it is marked stale and its series
/// leave the text output; the age gauge shows its age at every sweep.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [JobQueue.defaultNodeMetricsStaleAfter, JobQueue.nodeMetricsStaleAfterRange.lowerBound])
func aReportPastItsBoundIsStale(bound: Int64) async throws {
  let harness = try Harness(nodeMetricsStaleAfter: bound)
  try await harness.report(samples: [offers(2)])
  let age = { harness.queue.metrics.value(MetricCatalogue.nodeMetricsReportAgeSeconds, ["node": Fleet.mac]) }
  #expect(age() == 0)
  try await harness.sweep(after: TimeInterval(bound))
  #expect(
    try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0).nodes?.first?.stale == false)
  #expect(age() == Double(bound))
  try await harness.sweep(after: 1)
  let snapshot = try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0)
  #expect(snapshot.nodes?.first?.stale == true)
  #expect(!PrometheusTextEncoder.encode(harness.queue.textSnapshot(of: snapshot)).contains("worker_offers"))
  #expect(
    !PrometheusTextEncoder.encode(harness.queue.scrapeSnapshot(collectedAt: 0)).contains("worker_offers"))
  #expect(age() == Double(bound + 1))
  try await harness.sweep(after: 100)
  #expect(age() == Double(bound + 101))
  // The node's next report is fresh again.
  try await harness.report(sequence: 2, samples: [offers(3)])
  #expect(
    try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0).nodes?.first?.stale == false)
  #expect(age() == 0)
}

@Test(.timeLimit(.minutes(1))) func theStaleBoundIsTheLostThresholdByDefault() {
  #expect(JobQueue.defaultNodeMetricsStaleAfter == 180)
  #expect(JobQueue.nodeMetricsStaleAfterRange == 60...3_600)
}

/// With the export off, the text output carries the coordinator's own series only, so a fleet that scrapes its
/// workers counts nothing twice; the JSON still lists the reports.
@Test(.timeLimit(.minutes(1))) func withTheExportOffTheTextCarriesNoReport() async throws {
  let harness = try Harness(exportsNodeReports: false)
  try await harness.report(samples: [offers(2)])
  let snapshot = try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0)
  #expect(snapshot.nodes?.count == 1)
  #expect(!PrometheusTextEncoder.encode(harness.queue.textSnapshot(of: snapshot)).contains("worker_offers"))
  #expect(
    !PrometheusTextEncoder.encode(harness.queue.scrapeSnapshot(collectedAt: 0)).contains("worker_offers"))
}

/// A node's report as it was signed, for a client to verify: only to a holder of `metrics.read`.
@Test(.timeLimit(.minutes(1))) func aReportIsServedAsSignedToAHolderOfMetricsRead() async throws {
  let harness = try Harness()
  let report = try await harness.report(samples: [offers(2)])
  #expect(try await harness.queue.nodeMetricsReport(of: Fleet.mac, for: Fleet.laptop) == report)
  await expectRejection(.notFound) {
    _ = try await harness.queue.nodeMetricsReport(of: Fleet.otherMac, for: Fleet.laptop)
  }
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    _ = try await harness.queue.nodeMetricsReport(of: Fleet.mac, for: Fleet.agent)
  }
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    _ = try await harness.queue.nodeMetricsReport(of: Fleet.mac, for: Fleet.mac)
  }
}
