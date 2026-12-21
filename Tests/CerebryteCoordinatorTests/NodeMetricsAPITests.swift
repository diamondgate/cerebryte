import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteQueue

// `reportNodeMetrics`, PUT /nodes/metrics (docs/spec/job-queue.md, "Worker reports"): a node's signed report, taken
// with 204, refused with its problem and counted like every refusal of the API.

@Test(.timeLimit(.minutes(1))) func aNodesReportIsTakenAndAnOlderOneIsStale() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let newer = try fleet.nodeMetrics(sequence: 2)
  let older = try fleet.nodeMetrics(sequence: 1)
  try await coordinator.application().test(.router) { client in
    let taken = try await client.put("/nodes/metrics", newer)
    #expect(taken.status == .noContent)
    let stale = try await client.put("/nodes/metrics", older)
    #expect(stale.status == .conflict)
    #expect(stale.problem?.reason == "stale_report")
    let again = try await client.put("/nodes/metrics", newer)
    #expect(again.status == .conflict)
    #expect(again.problem?.reason == "replayed")
  }
  #expect(await coordinator.queue.heldNodeMetrics[Fleet.mac]?.encoded == newer)
  #expect(
    coordinator.queue.metrics.series(MetricCatalogue.queueRejectionsTotal) == [
      ["operation": "reportNodeMetrics", "reason": "stale_report"]: 1,
      ["operation": "reportNodeMetrics", "reason": "replayed"]: 1,
    ])
}

/// A report refused once its signer is known is logged with the node and why.
@Test(.timeLimit(.minutes(1))) func aRefusedReportIsLoggedWithItsNode() {
  let log = CapturedLog()
  CoordinatorServer.noticeLogger(Logger(label: "test") { _ in log })(
    .metricsReportRefused(node: Fleet.mac, reason: "stale_report"))
  #expect(log.all.map(\.1) == ["metrics_report_refused"])
  #expect(log.all.first?.0 == .info)
  #expect(log.all.first?.2 == ["node_id": "\(Fleet.mac)", "reason": "stale_report"])
}

/// A report over the request limit is refused unread, before any check.
@Test(.timeLimit(.minutes(1))) func aReportOver64KiBIsRefusedUnread() async throws {
  let coordinator = try Coordinator()
  let oversized = try coordinator.fleet.nodeMetrics(
    samples: Array(
      repeating: NodeMetricSample(
        name: "worker_offers_total",
        labels: ["result": "refused", "reason": String(repeating: "x", count: 200)], value: 1),
      count: NodeMetricsBody.maximumSamples))
  #expect(oversized.count > CoordinatorAPI.requestBodyLimit)
  try await coordinator.application().test(.router) { client in
    let refused = try await client.put("/nodes/metrics", oversized)
    #expect(refused.status == .contentTooLarge)
    #expect(refused.problem?.reason == "body_too_large")
  }
  #expect(await coordinator.queue.heldNodeMetrics.isEmpty)
}

/// Only a node reports: an operator's signed report is refused for its kind.
@Test(.timeLimit(.minutes(1))) func aReportSignedByAnOperatorIsRefused() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    let refused = try await client.put("/nodes/metrics", try coordinator.fleet.nodeMetrics(by: Fleet.laptop))
    #expect(refused.status == .forbidden)
    #expect(refused.problem?.reason == "wrong_identity_kind")
  }
}
