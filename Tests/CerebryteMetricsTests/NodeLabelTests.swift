import Testing

@testable import CerebryteMetrics

/// A worker's series carry its node id as a constant `node` label (docs/spec/metrics.md, "Workers"), so its own
/// scrape and the coordinator's aggregate name the same series alike.
@Suite(.timeLimit(.minutes(1)))
struct NodeLabelTests {
  @Test(.timeLimit(.minutes(1))) func everySampleGainsTheNodeLabel() throws {
    let node = try #require(MetricNodeID("mac-1"))
    let registry = MetricRegistry(role: .worker, nodeID: node, startedAt: 1_700_000_000)
    registry.increment(
      MetricCatalogue.workerOffersTotal, labels: [LabelValue(OfferResult.admitted), LabelValue(Reason.none)])
    registry.set(MetricCatalogue.workerAttemptsRunning, to: 2)
    let labeled = registry.snapshot(collectedAt: 1_700_000_010).labeled(node: node)
    let samples = labeled.families.flatMap(\.samples)
    #expect(!samples.isEmpty)
    #expect(samples.allSatisfy { $0.labels["node"] == "mac-1" })
    let offers = try #require(labeled.families.first { $0.name == "cerebryte_worker_offers_total" })
    #expect(offers.samples.map(\.labels) == [["node": "mac-1", "result": "admitted", "reason": "none"]])
    let text = PrometheusTextEncoder.encode(labeled)
    #expect(text.contains("cerebryte_worker_attempts_running{node=\"mac-1\"} 2\n"))
  }

  /// A sample that names a node already, such as a per-node family, keeps its own.
  @Test(.timeLimit(.minutes(1))) func aSampleThatNamesANodeKeepsIt() throws {
    let worker = try #require(MetricNodeID("mac-1"))
    let other = try #require(MetricNodeID("mac-2"))
    let registry = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)
    registry.set(MetricCatalogue.nodeHeartbeatAgeSeconds, to: 3, labels: [LabelValue(node: other)])
    let labeled = registry.snapshot(collectedAt: 0).labeled(node: worker)
    let ages = try #require(labeled.families.first { $0.name == "cerebryte_node_heartbeat_age_seconds" })
    #expect(ages.samples.map(\.labels) == [["node": "mac-2"]])
  }
}
