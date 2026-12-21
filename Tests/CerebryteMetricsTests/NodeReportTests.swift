import Foundation
import Testing

@testable import CerebryteMetrics

/// The coordinator's snapshot lists the reports it holds under `nodes`; the text output carries the series of the
/// fresh ones beside its own (docs/spec/metrics.md, "Worker reports").
@Suite(.timeLimit(.minutes(1)))
struct NodeReportTests {
  private func families(_ node: String, offers: Int64) throws -> [MetricsSnapshot.Family] {
    let id = try #require(MetricNodeID(node))
    let samples = try [
      ReportedSample(
        name: "worker_offers_total", labels: ["result": "admitted", "reason": "none"], value: offers),
      ReportedSample(name: "worker_attempts_running", labels: [:], value: 1),
    ].map { try #require($0) }
    return MetricsSnapshot.families(of: samples, node: id)
  }

  private func snapshot(nodes: [MetricsSnapshot.NodeReport]?) -> MetricsSnapshot {
    let registry = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 100)
    registry.increment(MetricCatalogue.handshakesTotal, labels: [LabelValue(HandshakeResult.opened)])
    var snapshot = registry.snapshot(collectedAt: 250)
    snapshot.nodes = nodes
    return snapshot
  }

  private func report(_ node: String, offers: Int64, stale: Bool = false) throws -> MetricsSnapshot.NodeReport
  {
    MetricsSnapshot.NodeReport(
      nodeID: node, startedAt: 90, sequence: 3, receivedAt: 240, stale: stale,
      families: try families(node, offers: offers))
  }

  @Test(.timeLimit(.minutes(1))) func aReportHasTheDocumentedShape() throws {
    let data = try JSONMetricsEncoder.encode(snapshot(nodes: [try report("mac-1", offers: 4)]))
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(root.keys) == ["process", "families", "nodes"])
    let node = try #require((root["nodes"] as? [[String: Any]])?.first)
    #expect(Set(node.keys) == ["node_id", "started_at", "sequence", "received_at", "stale", "families"])
    #expect(node["node_id"] as? String == "mac-1")
    #expect(node["started_at"] as? Int == 90)
    #expect(node["sequence"] as? Int == 3)
    #expect(node["received_at"] as? Int == 240)
    #expect(node["stale"] as? Bool == false)
    let snapshot = snapshot(nodes: [try report("mac-1", offers: 4)])
    #expect(
      try JSONDecoder().decode(MetricsSnapshot.self, from: JSONMetricsEncoder.encode(snapshot)) == snapshot)
  }

  /// A registry's own snapshot has no `nodes`: only the coordinator holds reports.
  @Test(.timeLimit(.minutes(1))) func aRegistrysSnapshotListsNoNodes() throws {
    let data = try JSONMetricsEncoder.encode(snapshot(nodes: nil))
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(root["nodes"] == nil)
  }

  /// Each family is written once, with the samples of every fresh report under it; a stale report's series are
  /// left out, so a scraper sees them end rather than hold still.
  @Test(.timeLimit(.minutes(1))) func theTextCarriesTheFreshReportsSeriesOnce() throws {
    let exported = snapshot(nodes: [
      try report("mac-1", offers: 4), try report("mac-2", offers: 6),
      try report("mac-3", offers: 9, stale: true),
    ]).withFreshReports()
    let text = PrometheusTextEncoder.encode(exported)
    let lines = text.split(separator: "\n").map(String.init)
    #expect(lines.filter { $0 == "# TYPE cerebryte_worker_offers_total counter" }.count == 1)
    #expect(lines.contains(#"cerebryte_worker_offers_total{node="mac-1",reason="none",result="admitted"} 4"#))
    #expect(lines.contains(#"cerebryte_worker_offers_total{node="mac-2",reason="none",result="admitted"} 6"#))
    #expect(!text.contains("mac-3"))
    #expect(lines.contains(#"cerebryte_handshakes_total{result="opened"} 1"#))
    #expect(exported.families.map(\.name) == exported.families.map(\.name).sorted())
    #expect(exported.nodes?.count == 3)
  }
}
