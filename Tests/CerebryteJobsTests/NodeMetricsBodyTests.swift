import CerebryteJobs
import CerebryteProtocol
import Foundation
import Testing

// The `node-metrics` body (docs/spec/metrics.md, "Worker reports"): read strictly, and refused as a whole only for
// what no sample check can drop.

private func body(_ json: String) throws -> NodeMetricsBody {
  try StrictJSONBody.decode(NodeMetricsBody.self, from: Data(json.utf8))
}

@Test(.timeLimit(.minutes(1))) func aReportBodyIsReadByItsWireNames() throws {
  let decoded = try body(
    #"""
    {"started_at": 1800000000, "sequence": 2, "collected_at": 1800000120,
     "samples": [{"name": "worker_offers_total", "labels": {"result": "admitted", "reason": "none"}, "value": 4}]}
    """#)
  #expect(
    decoded
      == NodeMetricsBody(
        startedAt: 1_800_000_000, sequence: 2, collectedAt: 1_800_000_120,
        samples: [
          NodeMetricSample(
            name: "worker_offers_total", labels: ["result": "admitted", "reason": "none"], value: 4)
        ]))
  #expect(throws: Never.self) { try decoded.validated() }
}

/// A body of `samples`, the JSON of its sample list.
private func reportJSON(samples: String, extra: String = "") -> String {
  #"{"started_at": 1, "sequence": 1, "collected_at": 1, "samples": \#(samples)\#(extra)}"#
}

@Test(.timeLimit(.minutes(1))) func aReportBodyWithAFieldItDoesNotDefineIsRefused() {
  #expect(throws: StrictJSONBodyError.unknownField) {
    try body(reportJSON(samples: "[]", extra: #", "node_id": "mac-2""#))
  }
  #expect(throws: StrictJSONBodyError.unknownField) {
    try body(reportJSON(samples: #"[{"name": "x", "labels": {}, "value": 1, "unit": "s"}]"#))
  }
  #expect(throws: StrictJSONBodyError.nonIntegerNumber) {
    try body(reportJSON(samples: #"[{"name": "x", "labels": {}, "value": 0.5}]"#))
  }
}

/// The sequence starts at 1; times are Unix seconds; a report holds at most 512 samples.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (NodeMetricsBody(startedAt: 1, sequence: 0, collectedAt: 1, samples: []), "sequence starts at 1"),
    (
      NodeMetricsBody(startedAt: -1, sequence: 1, collectedAt: 1, samples: []), "started_at is not negative"
    ),
    (
      NodeMetricsBody(startedAt: 1, sequence: 1, collectedAt: -1, samples: []), "collected_at is not negative"
    ),
    (
      NodeMetricsBody(
        startedAt: 1, sequence: 1, collectedAt: 1,
        samples: Array(
          repeating: NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 0),
          count: NodeMetricsBody.maximumSamples + 1)),
      "samples lists at most 512"
    ),
  ])
func aReportBodyBreakingItsRulesIsRefused(body: NodeMetricsBody, detail: String) {
  #expect(throws: JobBodyError.invalidBody(detail)) { try body.validated() }
}

@Test(.timeLimit(.minutes(1))) func aReportIsANodeObjectForTheCoordinator() {
  #expect(ObjectType.nodeMetrics.name == "node-metrics")
  #expect(JobObjects.maximumLifetimes[.nodeMetrics] == 120)
  #expect(JobObjects.audience(for: .nodeMetrics) == "coordinator")
  #expect(NodeMetricsBody.maximumSamples == 512)
}
