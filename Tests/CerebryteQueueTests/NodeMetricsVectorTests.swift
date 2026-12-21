import CerebryteJobs
import Foundation
import Testing

@testable import CerebryteQueue

// Worker report vectors (spec/vectors/node-metrics.json, docs/spec/metrics.md, "Worker reports"): report bodies and
// what a coordinator takes of each, so another implementation can check its own. The file holds no keys, so it is
// generated deterministically. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func nodeMetricsVectorsCheckAsSpecified() throws {
  #expect(try NodeMetricsVectorFile.load().mismatches() == [])
}

@Test(.timeLimit(.minutes(1))) func nodeMetricsVectorsAreTheGeneratorsOutput() throws {
  #expect(
    try NodeMetricsVectorFile.encoded(NodeMetricsVectorFile.generated())
      == Data(contentsOf: NodeMetricsVectorFile.url))
}

@Test(.timeLimit(.minutes(1))) func nodeMetricsVectorsCoverTakingDroppingAndRefusing() throws {
  let cases = try NodeMetricsVectorFile.load().cases
  #expect(cases.contains { $0.refused == nil && $0.dropped == 0 && !$0.kept.isEmpty })
  #expect(cases.contains { $0.refused == nil && $0.dropped > 0 })
  #expect(cases.contains { $0.refused != nil })
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeNodeMetricsVectors() throws {
  try NodeMetricsVectorFile.encoded(NodeMetricsVectorFile.generated()).write(to: NodeMetricsVectorFile.url)
}

// MARK: - File format

struct NodeMetricsVectorFile: Codable {
  static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("spec/vectors/node-metrics.json")

  var description: String
  var maximumSamples: Int
  var cases: [NodeMetricsVectorCase]

  enum CodingKeys: String, CodingKey {
    case description
    case maximumSamples = "maximum_samples"
    case cases
  }

  static func load() throws -> NodeMetricsVectorFile {
    try JSONDecoder().decode(NodeMetricsVectorFile.self, from: Data(contentsOf: url))
  }

  static func encoded(_ file: NodeMetricsVectorFile) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(file) + Data("\n".utf8)
  }

  func mismatches() -> [String] {
    var found: [String] = []
    if maximumSamples != NodeMetricsBody.maximumSamples { found.append("maximum_samples differs") }
    for vectorCase in cases where vectorCase.expected != NodeMetricsVectorCase.taken(of: vectorCase.body) {
      found.append(vectorCase.name)
    }
    return found
  }

  static func generated() -> NodeMetricsVectorFile {
    NodeMetricsVectorFile(
      description: """
        node-metrics bodies and what a coordinator takes of each: the samples it keeps, how many it drops as \
        unknown or repeated, or the reason it refuses the report whole. Samples are kept in the order sent. See \
        docs/spec/metrics.md, "Worker reports".
        """,
      maximumSamples: NodeMetricsBody.maximumSamples,
      cases: [
        .init(
          "every sample known",
          samples: [
            sample("worker_offers_total", ["result": "admitted", "reason": "none"], 12),
            sample("worker_offers_total", ["result": "refused", "reason": "insufficient_capacity"], 2),
            sample("worker_restart_recoveries_total", ["kind": "interrupted_run"], 1),
            sample("worker_attempts_running", [:], 1),
          ]),
        .init(
          "unknown names dropped",
          samples: [
            sample("worker_attempts_running", [:], 0),
            sample("worker_gpu_temperature_celsius", [:], 61),
            sample("queue_jobs", ["state": "queued"], 3),
          ]),
        .init(
          "labels outside their sets dropped",
          samples: [
            sample("worker_memory_pressure_events_total", ["level": "warning"], 4),
            sample("worker_memory_pressure_events_total", ["level": "severe"], 1),
            sample("worker_offers_total", ["result": "admitted"], 1),
            sample("worker_attempts_running", ["node": "mac-2"], 1),
            sample("worker_outbox_retries_total", ["reason": "job 3f9a"], 1),
          ]),
        .init(
          "a series sent twice kept once, as first sent",
          samples: [sample("worker_outbox_results", [:], 2), sample("worker_outbox_results", [:], 5)]),
        .init(
          "negative values dropped",
          samples: [sample("worker_swap_used_bytes", [:], -1), sample("worker_outbox_results", [:], 0)]),
        .init("sequence below 1 refused", sequence: 0, samples: []),
        .init(
          "run_id not 32 lowercase hex digits refused", runID: "0F1E2D3C4B5A69788796A5B4C3D2E1F0", samples: []
        ),
        .init(
          "more than the maximum samples refused",
          samples: Array(
            repeating: sample("worker_attempts_running", [:], 0), count: NodeMetricsBody.maximumSamples + 1)),
      ])
  }

  private static func sample(_ name: String, _ labels: [String: String], _ value: Int64) -> NodeMetricSample {
    NodeMetricSample(name: name, labels: labels, value: value)
  }
}

struct NodeMetricsVectorCase: Codable {
  /// What the coordinator takes of a body.
  struct Taken: Equatable {
    var refused: String?
    var kept: [NodeMetricSample]
    var dropped: Int
  }

  var name: String
  var body: NodeMetricsBody
  var refused: String?
  var kept: [NodeMetricSample]
  var dropped: Int

  init(
    _ name: String, runID: String = "0f1e2d3c4b5a69788796a5b4c3d2e1f0", sequence: Int64 = 1,
    samples: [NodeMetricSample]
  ) {
    self.name = name
    body = NodeMetricsBody(
      runID: runID, startedAt: 1_800_000_000, sequence: sequence,
      collectedAt: 1_800_000_060, samples: samples)
    let taken = Self.taken(of: body)
    refused = taken.refused
    kept = taken.kept
    dropped = taken.dropped
  }

  var expected: Taken { Taken(refused: refused, kept: kept, dropped: dropped) }

  static func taken(of body: NodeMetricsBody) -> Taken {
    switch Result(catching: { () throws(JobBodyError) in try NodeMetricsReport.checked(body) }) {
    case .success(let checked):
      let kept = checked.kept.map {
        NodeMetricSample(name: $0.family.name, labels: $0.labels, value: $0.value)
      }
      return Taken(refused: nil, kept: kept, dropped: checked.dropped)
    case .failure(let error):
      return Taken(refused: error.reason, kept: [], dropped: 0)
    }
  }
}
