import CerebryteProtocol
import Foundation

/// `node-metrics`: a worker's metrics, its totals since it started, never deltas (docs/spec/metrics.md, "Worker
/// reports"). The signer is the node reported on; the body names no node. The coordinator checks each sample
/// against the catalogue itself, so a sample it does not know costs that sample, not the report.
public struct NodeMetricsBody: Codable, Equatable, Sendable {
  /// The most samples one report holds.
  public static let maximumSamples = 512
  /// The most a worker's encoded body holds, leaving the header and signatures room within the coordinator's
  /// 64 KiB request limit.
  public static let maximumEncodedCount = 56 << 10

  /// This run of the worker: 16 random bytes as 32 lowercase hex digits, new at each start, so a restart is told
  /// from a report out of order without trusting the clock.
  public var runID: String
  /// When the worker started, in Unix seconds: its counters count from then.
  public var startedAt: Int64
  /// From 1, rising with each report of the run.
  public var sequence: Int64
  /// When the samples were read, in Unix seconds.
  public var collectedAt: Int64
  public var samples: [NodeMetricSample]

  public init(
    runID: String, startedAt: Int64, sequence: Int64, collectedAt: Int64, samples: [NodeMetricSample]
  ) {
    self.runID = runID
    self.startedAt = startedAt
    self.sequence = sequence
    self.collectedAt = collectedAt
    self.samples = samples
  }

  /// A run id for a new start of the worker.
  public static func newRunID() -> String { randomBytes(count: runIDByteCount).lowercaseHex }

  private static let runIDByteCount = 16

  enum CodingKeys: String, CodingKey {
    case runID = "run_id"
    case startedAt = "started_at"
    case sequence
    case collectedAt = "collected_at"
    case samples
  }

  /// How far past its header's `issued_at` a time in the body may run: a report's longest lifetime, so clock skew
  /// is allowed for but a time far ahead cannot pin the report its node holds.
  public static let maximumSecondsPastIssue: Int64 = 120

  /// Refuses a report whole only for what dropping a sample cannot mend; `issuedAt` is its header's.
  public func validated(issuedAt: Int64) throws(JobBodyError) {
    guard Data(lowercaseHex: runID, count: Self.runIDByteCount) != nil else {
      throw .invalidBody("run_id is 32 lowercase hex digits")
    }
    guard sequence >= 1 else { throw .invalidBody("sequence starts at 1") }
    guard sequence <= maximumInteger else { throw .invalidBody("sequence is at most 2^53 - 1") }
    guard startedAt >= 0 else { throw .invalidBody("started_at is not negative") }
    guard collectedAt >= 0 else { throw .invalidBody("collected_at is not negative") }
    let bound = issuedAt.addingReportingOverflow(Self.maximumSecondsPastIssue)
    let latest = bound.overflow ? Int64.max : bound.partialValue
    guard startedAt <= latest else { throw .invalidBody("started_at is at most issued_at + 120") }
    guard startedAt <= collectedAt, collectedAt <= latest else {
      throw .invalidBody("collected_at is from started_at to issued_at + 120")
    }
    guard samples.count <= Self.maximumSamples else {
      throw .invalidBody("samples lists at most \(Self.maximumSamples)")
    }
    // A value JSON does not carry exactly between implementations is a malformed report, not a newer catalog.
    guard samples.allSatisfy({ $0.value <= NodeMetricSample.maximumValue }) else {
      throw .invalidBody("a sample's value is at most 2^53 - 1")
    }
  }
}

/// One series of a report: a family of the catalogue by its name without the namespace, its labels, and its value.
public struct NodeMetricSample: Codable, Equatable, Sendable {
  /// The largest value a sample holds: 2^53 - 1, the largest integer JSON carries exactly (RFC 7493).
  public static let maximumValue = maximumInteger

  public var name: String
  public var labels: [String: String]
  public var value: Int64

  public init(name: String, labels: [String: String], value: Int64) {
    self.name = name
    self.labels = labels
    self.value = value
  }
}
