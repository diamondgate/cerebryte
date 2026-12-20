import CerebryteMetrics
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct JSONMetricsEncoderTests {
  private func populated() throws -> MetricRegistry {
    let registry = MetricRegistry(role: .coordinator, nodeID: MetricNodeID("coordinator-1"), startedAt: 100)
    registry.increment(
      MetricCatalogue.queueTransitionsTotal, by: 3,
      labels: [LabelValue(JobStateLabel.queued), LabelValue(TransitionReasonLabel.submitted)])
    registry.set(
      MetricCatalogue.nodeHeartbeatAgeSeconds, to: 2.5,
      labels: [LabelValue(node: try #require(MetricNodeID("worker-1")))])
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: 0.5)
    return registry
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func theSnapshotRoundTripsThroughItsTypes() throws {
    let snapshot = try populated().snapshot(collectedAt: 250)
    let data = try JSONMetricsEncoder.encode(snapshot)
    #expect(try JSONDecoder().decode(MetricsSnapshot.self, from: data) == snapshot)
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func theDocumentHasTheDocumentedShape() throws {
    let data = try JSONMetricsEncoder.encode(try populated().snapshot(collectedAt: 250))
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(root.keys) == ["process", "families"])
    let process = try #require(root["process"] as? [String: Any])
    #expect(Set(process.keys) == ["role", "node_id", "version", "started_at", "collected_at"])
    #expect(process["role"] as? String == "coordinator")
    #expect(process["started_at"] as? Double == 100)
    #expect(process["collected_at"] as? Double == 250)
    let families = try #require(root["families"] as? [[String: Any]])
    let transitions = try #require(
      families.first { $0["name"] as? String == "cerebryte_queue_transitions_total" })
    #expect(Set(transitions.keys) == ["name", "type", "help", "samples"])
    #expect(transitions["type"] as? String == "counter")
    let sample = try #require((transitions["samples"] as? [[String: Any]])?.first)
    #expect(Set(sample.keys) == ["labels", "value"])
    #expect(sample["value"] as? Double == 3)
    #expect(sample["labels"] as? [String: String] == ["to": "queued", "reason": "submitted"])
    let age = try #require(families.first { $0["name"] as? String == "cerebryte_node_heartbeat_age_seconds" })
    #expect(age["unit"] as? String == "seconds")
    let summary = try #require(families.first { $0["name"] as? String == "cerebryte_handshake_seconds" })
    #expect(summary["type"] as? String == "summary")
    let observed = try #require((summary["samples"] as? [[String: Any]])?.first)
    #expect(Set(observed.keys) == ["labels", "count", "sum"])
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func sameSnapshotSameBytes() throws {
    let snapshot = try populated().snapshot(collectedAt: 250)
    #expect(try JSONMetricsEncoder.encode(snapshot) == JSONMetricsEncoder.encode(snapshot))
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func aValueThatIsNotFiniteIsRefusedNotWritten() {
    let snapshot = MetricsSnapshot(
      process: .init(role: .worker, nodeID: nil, version: "0", startedAt: 0, collectedAt: 0),
      families: [
        .init(
          name: "cerebryte_x", type: .gauge, help: "h", unit: nil, samples: [.init(labels: [:], value: .nan)])
      ])
    #expect(throws: (any Error).self) { try JSONMetricsEncoder.encode(snapshot) }
  }
}
