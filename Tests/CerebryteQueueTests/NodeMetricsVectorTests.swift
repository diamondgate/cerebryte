import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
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

@Test(.timeLimit(.minutes(1))) func nodeMetricsVectorsCoverTheLargestValue() throws {
  let cases = try NodeMetricsVectorFile.load().cases
  let largest: Int64 = (1 << 53) - 1
  #expect(cases.contains { $0.refused != nil && $0.body.samples.contains { $0.value > largest } })
  #expect(cases.contains { $0.kept.contains { $0.value == largest } })
  #expect(cases.contains { $0.refused != nil && $0.body.sequence > largest })
  #expect(cases.contains { $0.refused == nil && $0.body.sequence == largest })
}

@Test(.timeLimit(.minutes(1))) func nodeMetricsVectorsCoverTheTimeBounds() throws {
  let cases = try NodeMetricsVectorFile.load().cases
  let bound = { (vectorCase: NodeMetricsVectorCase) in vectorCase.issuedAt + 120 }
  #expect(cases.contains { $0.refused != nil && $0.body.startedAt > bound($0) })
  #expect(cases.contains { $0.refused != nil && $0.body.collectedAt > bound($0) })
  #expect(cases.contains { $0.refused != nil && $0.body.collectedAt < $0.body.startedAt })
  #expect(cases.contains { $0.refused == nil && $0.body.collectedAt == bound($0) })
}

/// The bytes strict parsing refuses before any rule of the body is looked at, and a body that parses but breaks
/// one, each with the reason a coordinator answers; and bytes it takes, in another member order and spacing.
@Test(.timeLimit(.minutes(1))) func nodeMetricsVectorsCoverTheBytesStrictParsingRefuses() throws {
  let cases = try NodeMetricsVectorFile.load().encodedCases
  #expect(
    Set(cases.compactMap(\.refused))
      == ["unknown_field", "duplicate_member_name", "non_integer_number", "malformed_body", "invalid_body"])
  #expect(cases.contains { $0.refused == nil && !$0.kept.isEmpty && $0.dropped > 0 })
  #expect(cases.count >= 10)
}

/// The coordinator answers each byte-level case as it says, signed by a node and sent as any report is: refused
/// with its reason, or taken with the samples it keeps, each from a node of its own.
@Test(.timeLimit(.minutes(1))) func theCoordinatorAnswersEachEncodedCaseAsItSays() async throws {
  let harness = try Harness()
  for encodedCase in try NodeMetricsVectorFile.load().encodedCases {
    let signed = try harness.fleet.sign(
      .nodeMetrics, body: encodedCase.body, by: Fleet.mac, issuedAt: encodedCase.issuedAt, lifetime: 120)
    let reason = await refusal { try await harness.queue.reportNodeMetrics(signed) }
    #expect(reason == encodedCase.refused, "\(encodedCase.name)")
    guard encodedCase.refused == nil else { continue }
    let held = await harness.queue.heldNodeMetrics[Fleet.mac]?.samples.map {
      NodeMetricSample(name: $0.family.name, labels: $0.labels, value: $0.value)
    }
    #expect(held == encodedCase.kept, "\(encodedCase.name)")
  }
}

private func refusal(_ body: () async throws -> Void) async -> String? {
  do {
    try await body()
    return nil
  } catch {
    return (error as? QueueRejection)?.reason
  }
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
  /// Bodies as bytes, for what only the bytes can show: strict parsing's refusals.
  var encodedCases: [NodeMetricsEncodedCase]

  enum CodingKeys: String, CodingKey {
    case description
    case maximumSamples = "maximum_samples"
    case cases
    case encodedCases = "encoded_cases"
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
    for vectorCase in cases
    where vectorCase.expected
      != NodeMetricsVectorCase.taken(of: vectorCase.body, issuedAt: vectorCase.issuedAt)
    {
      found.append(vectorCase.name)
    }
    for encodedCase in encodedCases
    where encodedCase.expected
      != NodeMetricsEncodedCase.taken(of: encodedCase.body, issuedAt: encodedCase.issuedAt)
    {
      found.append(encodedCase.name)
    }
    return found
  }

  static func generated() -> NodeMetricsVectorFile {
    NodeMetricsVectorFile(
      description: """
        node-metrics bodies and what a coordinator takes of each: the samples it keeps, how many it drops as \
        unknown or repeated, or the reason it refuses the report whole. Samples are kept in the order sent. \
        encoded_cases are exact body bytes, base64, each with the reason it is refused, strict parsing's first. \
        issued_at is the signed header's. See docs/spec/metrics.md, "Worker reports".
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
        .init(
          "values up to 2^53 - 1 taken",
          samples: [sample("worker_swap_used_bytes", [:], NodeMetricSample.maximumValue)]),
        .init(
          "a value past 2^53 - 1 refused",
          samples: [sample("worker_swap_used_bytes", [:], NodeMetricSample.maximumValue + 1)]),
        .init("sequence below 1 refused", sequence: 0, samples: []),
        .init("sequence up to 2^53 - 1 taken", sequence: NodeMetricSample.maximumValue),
        .init("sequence past 2^53 - 1 refused", sequence: NodeMetricSample.maximumValue + 1),
        .init(
          "started_at past issued_at + 120 refused", startedAt: 1_800_000_121, collectedAt: 1_800_000_121),
        .init("collected_at past issued_at + 120 refused", collectedAt: 1_800_000_121),
        .init("collected_at before started_at refused", collectedAt: 1_799_999_939),
        .init(
          "started_at and collected_at at issued_at + 120 taken", startedAt: 1_800_000_120,
          collectedAt: 1_800_000_120),
        .init(
          "run_id not 32 lowercase hex digits refused", runID: "0F1E2D3C4B5A69788796A5B4C3D2E1F0", samples: []
        ),
        .init(
          "more than the maximum samples refused",
          samples: Array(
            repeating: sample("worker_attempts_running", [:], 0), count: NodeMetricsBody.maximumSamples + 1)),
      ],
      encodedCases: encodedCases)
  }

  private static let encodedCases: [NodeMetricsEncodedCase] = [
    .init(
      "taken in another member order and spacing, an unknown name dropped",
      """
      {
        "samples": [
          {"value": 3, "labels": {}, "name": "worker_outbox_results"},
          {"labels": {}, "name": "worker_gpu_temperature_celsius", "value": 61}
        ],
        "collected_at": 1800000000, "sequence": 1, "started_at": 1799999940,
        "run_id": "0f1e2d3c4b5a69788796a5b4c3d2e1f0"
      }
      """),
    .init("an unknown field", #"{\#(prefix), "samples": [], "node": "mac-1"}"#),
    .init(
      "an unknown sample field",
      #"{\#(prefix), "samples": [{"name": "worker_outbox_results", "labels": {}, "value": 1, "unit": "s"}]}"#),
    .init("a duplicate key", #"{\#(prefix), "sequence": 2, "samples": []}"#),
    .init(
      "a fraction",
      #"{\#(prefix), "samples": [{"name": "worker_outbox_results", "labels": {}, "value": 1.0}]}"#),
    .init(
      "an exponent",
      #"{\#(prefix), "samples": [{"name": "worker_outbox_results", "labels": {}, "value": 1e2}]}"#),
    .init(
      "a sample without labels", #"{\#(prefix), "samples": [{"name": "worker_outbox_results", "value": 1}]}"#),
    .init("a null sample", #"{\#(prefix), "samples": [null]}"#),
    .init(
      "a null value",
      #"{\#(prefix), "samples": [{"name": "worker_outbox_results", "labels": {}, "value": null}]}"#),
    .init(
      "a negative start",
      #"{"run_id": "0f1e2d3c4b5a69788796a5b4c3d2e1f0", "started_at": -1, "sequence": 1, "collected_at": 1800000000, "samples": []}"#
    ),
    .init(
      "a negative collection",
      #"{"run_id": "0f1e2d3c4b5a69788796a5b4c3d2e1f0", "started_at": 1799999940, "sequence": 1, "collected_at": -1, "samples": []}"#
    ),
    .init(
      "a value past Int64",
      #"{\#(prefix), "samples": [{"name": "worker_outbox_results", "labels": {}, "value": 9223372036854775808}]}"#
    ),
    .init(
      "a sequence past Int64",
      #"{"run_id": "0f1e2d3c4b5a69788796a5b4c3d2e1f0", "started_at": 1799999940, "sequence": 9223372036854775808, "collected_at": 1800000000, "samples": []}"#
    ),
  ]

  /// Every member but `samples` of a body taken whole.
  private static let prefix =
    #""run_id": "0f1e2d3c4b5a69788796a5b4c3d2e1f0", "started_at": 1799999940, "sequence": 1, "collected_at": 1800000000"#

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
  /// The header's issued_at, which bounds the body's times.
  var issuedAt: Int64
  var body: NodeMetricsBody
  var refused: String?
  var kept: [NodeMetricSample]
  var dropped: Int

  init(
    _ name: String, runID: String = "0f1e2d3c4b5a69788796a5b4c3d2e1f0", startedAt: Int64 = 1_799_999_940,
    sequence: Int64 = 1, collectedAt: Int64 = 1_800_000_000, samples: [NodeMetricSample] = []
  ) {
    self.name = name
    issuedAt = 1_800_000_000
    body = NodeMetricsBody(
      runID: runID, startedAt: startedAt, sequence: sequence, collectedAt: collectedAt, samples: samples)
    let taken = Self.taken(of: body, issuedAt: issuedAt)
    refused = taken.refused
    kept = taken.kept
    dropped = taken.dropped
  }

  var expected: Taken { Taken(refused: refused, kept: kept, dropped: dropped) }

  enum CodingKeys: String, CodingKey {
    case name
    case issuedAt = "issued_at"
    case body, refused, kept, dropped
  }

  static func taken(of body: NodeMetricsBody, issuedAt: Int64) -> Taken {
    switch Result(catching: { () throws(JobBodyError) in
      try NodeMetricsReport.checked(body, issuedAt: issuedAt)
    }) {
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

/// A body as exact bytes, and what a coordinator takes of it: the reason it refuses it, or the samples it keeps
/// and how many it drops.
struct NodeMetricsEncodedCase: Codable {
  var name: String
  var issuedAt: Int64
  var bodyBase64: String
  var refused: String?
  var kept: [NodeMetricSample]
  var dropped: Int

  enum CodingKeys: String, CodingKey {
    case name
    case issuedAt = "issued_at"
    case bodyBase64 = "body_base64"
    case refused, kept, dropped
  }

  init(_ name: String, _ json: String) {
    self.name = name
    issuedAt = 1_800_000_000
    bodyBase64 = Data(json.utf8).base64EncodedString()
    let taken = Self.taken(of: Data(json.utf8), issuedAt: issuedAt)
    refused = taken.refused
    kept = taken.kept
    dropped = taken.dropped
  }

  var body: Data { Data(base64Encoded: bodyBase64) ?? Data() }

  var expected: NodeMetricsVectorCase.Taken { .init(refused: refused, kept: kept, dropped: dropped) }

  /// What the coordinator takes of `body`: refused for strict parsing's reason first, then for the body's rules.
  static func taken(of body: Data, issuedAt: Int64) -> NodeMetricsVectorCase.Taken {
    switch Result(catching: { () throws(StrictJSONBodyError) in
      try StrictJSONBody.decode(NodeMetricsBody.self, from: body)
    }) {
    case .success(let decoded): NodeMetricsVectorCase.taken(of: decoded, issuedAt: issuedAt)
    case .failure(let error): .init(refused: error.rawValue, kept: [], dropped: 0)
    }
  }
}
