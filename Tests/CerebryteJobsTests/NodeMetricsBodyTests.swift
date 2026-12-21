import CerebryteJobs
import CerebryteProtocol
import Foundation
import Testing

// The `node-metrics` body (docs/spec/metrics.md, "Worker reports"): read strictly, and refused as a whole only for
// what no sample check can drop.

private let validRunID = String(repeating: "ab", count: 16)

private func body(_ json: String) throws -> NodeMetricsBody {
  try StrictJSONBody.decode(NodeMetricsBody.self, from: Data(json.utf8))
}

@Test(.timeLimit(.minutes(1))) func aReportBodyIsReadByItsWireNames() throws {
  let decoded = try body(
    #"""
    {"run_id": "0123456789abcdef0123456789abcdef", "started_at": 1800000000, "sequence": 2,
     "collected_at": 1800000120,
     "samples": [{"name": "worker_offers_total", "labels": {"result": "admitted", "reason": "none"}, "value": 4}]}
    """#)
  #expect(
    decoded
      == NodeMetricsBody(
        runID: "0123456789abcdef0123456789abcdef", startedAt: 1_800_000_000, sequence: 2,
        collectedAt: 1_800_000_120,
        samples: [
          NodeMetricSample(
            name: "worker_offers_total", labels: ["result": "admitted", "reason": "none"], value: 4)
        ]))
  #expect(throws: Never.self) { try decoded.validated(issuedAt: 1_800_000_000) }
}

/// A body of `samples`, the JSON of its sample list.
private func reportJSON(samples: String, extra: String = "") -> String {
  #"{"run_id": "\#(validRunID)", "started_at": 1, "sequence": 1, "collected_at": 1, "samples": \#(samples)\#(extra)}"#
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

/// The sequence starts at 1; times are Unix seconds; a report holds at most 512 samples, each a value JSON carries
/// exactly, at most 2^53 - 1.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      NodeMetricsBody(
        runID: validRunID, startedAt: 1, sequence: 1, collectedAt: 1,
        samples: [NodeMetricSample(name: "worker_swap_used_bytes", labels: [:], value: 1 << 53)]),
      "a sample's value is at most 2^53 - 1"
    ),
    (
      NodeMetricsBody(
        runID: String(repeating: "AB", count: 16), startedAt: 1, sequence: 1, collectedAt: 1, samples: []),
      "run_id is 32 lowercase hex digits"
    ),
    (
      NodeMetricsBody(runID: "abcd", startedAt: 1, sequence: 1, collectedAt: 1, samples: []),
      "run_id is 32 lowercase hex digits"
    ),
    (
      NodeMetricsBody(runID: validRunID, startedAt: 1, sequence: 0, collectedAt: 1, samples: []),
      "sequence starts at 1"
    ),
    (
      NodeMetricsBody(runID: validRunID, startedAt: 1, sequence: 1 << 53, collectedAt: 1, samples: []),
      "sequence is at most 2^53 - 1"
    ),
    (
      NodeMetricsBody(runID: validRunID, startedAt: -1, sequence: 1, collectedAt: 1, samples: []),
      "started_at is not negative"
    ),
    (
      NodeMetricsBody(runID: validRunID, startedAt: 1, sequence: 1, collectedAt: -1, samples: []),
      "collected_at is not negative"
    ),
    (
      NodeMetricsBody(
        runID: validRunID, startedAt: 1, sequence: 1, collectedAt: 1,
        samples: Array(
          repeating: NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 0),
          count: NodeMetricsBody.maximumSamples + 1)),
      "samples lists at most 512"
    ),
  ])
func aReportBodyBreakingItsRulesIsRefused(body: NodeMetricsBody, detail: String) {
  #expect(throws: JobBodyError.invalidBody(detail)) { try body.validated(issuedAt: 1) }
}

/// No time in a report runs more than 120 s, a report's longest lifetime, past its header's issued_at, and it was
/// not collected before the run it counts began.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (1_121, 1_121, "started_at is at most issued_at + 120"),
    (Int64.max, Int64.max, "started_at is at most issued_at + 120"),
    (1_000, 1_121, "collected_at is from started_at to issued_at + 120"),
    (1_000, 999, "collected_at is from started_at to issued_at + 120"),
  ] as [(Int64, Int64, String)])
func aReportBodyTimedPastItsIssueIsRefused(startedAt: Int64, collectedAt: Int64, detail: String) {
  let timed = NodeMetricsBody(
    runID: validRunID, startedAt: startedAt, sequence: 1, collectedAt: collectedAt, samples: [])
  #expect(throws: JobBodyError.invalidBody(detail)) { try timed.validated(issuedAt: 1_000) }
}

@Test(.timeLimit(.minutes(1))) func aSampleValueAndSequenceOfTheLargestExactIntegerAreValid() {
  let largest = NodeMetricsBody(
    runID: validRunID, startedAt: 1, sequence: (1 << 53) - 1, collectedAt: 1,
    samples: [NodeMetricSample(name: "worker_swap_used_bytes", labels: [:], value: (1 << 53) - 1)])
  #expect(throws: Never.self) { try largest.validated(issuedAt: 1) }
}

@Test(.timeLimit(.minutes(1))) func aReportBodyTimedUpToItsBoundIsValid() {
  for (startedAt, collectedAt): (Int64, Int64) in [(1_120, 1_120), (0, 1_000), (0, 0)] {
    let timed = NodeMetricsBody(
      runID: validRunID, startedAt: startedAt, sequence: 1, collectedAt: collectedAt, samples: [])
    #expect(throws: Never.self) { try timed.validated(issuedAt: 1_000) }
  }
}

@Test(.timeLimit(.minutes(1))) func aReportIsANodeObjectForTheCoordinator() {
  #expect(ObjectType.nodeMetrics.name == "node-metrics")
  #expect(JobObjects.maximumLifetimes[.nodeMetrics] == 120)
  #expect(JobObjects.audience(for: .nodeMetrics) == "coordinator")
  #expect(NodeMetricsBody.maximumSamples == 512)
}

/// A run id is 16 random bytes, new for each start of the worker.
@Test(.timeLimit(.minutes(1))) func eachRunIDIsNew() throws {
  // 256 draws: a run id of fewer random bytes than 16 repeats among them, 16 random bytes never in practice, and
  // every byte position varies.
  let drawn = (0..<256).map { _ in NodeMetricsBody.newRunID() }
  #expect(Set(drawn).count == drawn.count)
  for position in 0..<16 {
    let start = 2 * position
    #expect(Set(drawn.map { $0.utf8.dropFirst(start).prefix(2).map { $0 } }).count > 1)
  }
  for runID in drawn.prefix(2) {
    #expect(runID.count == 32)
    #expect(runID.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
    #expect(throws: Never.self) {
      try NodeMetricsBody(runID: runID, startedAt: 1, sequence: 1, collectedAt: 1, samples: []).validated(
        issuedAt: 1)
    }
  }
  #expect(throws: StrictJSONBodyError.self) {
    try body(#"{"started_at": 1, "sequence": 1, "collected_at": 1, "samples": []}"#)
  }
}
