import Foundation

/// The process a snapshot describes.
public enum ProcessRole: String, Codable, Sendable {
  case coordinator, worker
}

/// A point-in-time copy of a registry, which both encoders turn into their formats (docs/spec/metrics.md).
public struct MetricsSnapshot: Codable, Equatable, Sendable {
  public struct Process: Codable, Equatable, Sendable {
    public var role: ProcessRole
    public var nodeID: String?
    public var version: String
    /// Unix seconds.
    public var startedAt: Double
    /// Unix seconds.
    public var collectedAt: Double

    public init(role: ProcessRole, nodeID: String?, version: String, startedAt: Double, collectedAt: Double) {
      self.role = role
      self.nodeID = nodeID
      self.version = version
      self.startedAt = startedAt
      self.collectedAt = collectedAt
    }

    enum CodingKeys: String, CodingKey {
      case role, version
      case nodeID = "node_id"
      case startedAt = "started_at"
      case collectedAt = "collected_at"
    }
  }

  public struct Sample: Codable, Equatable, Sendable {
    public var labels: [String: String]
    /// Set for a counter or a gauge.
    public var value: Double?
    /// Set, with ``sum``, for a summary.
    public var count: UInt64?
    public var sum: Double?

    public init(labels: [String: String], value: Double) {
      self.labels = labels
      self.value = value
    }

    public init(labels: [String: String], count: UInt64, sum: Double) {
      self.labels = labels
      self.count = count
      self.sum = sum
    }
  }

  public struct Family: Codable, Equatable, Sendable {
    /// The exported name, with the namespace.
    public var name: String
    public var type: MetricKind
    public var help: String
    /// Absent when the family has no unit.
    public var unit: String?
    public var samples: [Sample]

    public init(name: String, type: MetricKind, help: String, unit: String?, samples: [Sample]) {
      self.name = name
      self.type = type
      self.help = help
      self.unit = unit
      self.samples = samples
    }
  }

  public var process: Process
  public var families: [Family]

  public init(process: Process, families: [Family]) {
    self.process = process
    self.families = families
  }
}

extension MetricKind: Codable {}

extension MetricsSnapshot {
  /// The same snapshot with `node` as the `node` label of every sample that names no node: a worker's series, as
  /// its own scrape and the coordinator's aggregate both name them.
  public func labeled(node: MetricNodeID) -> MetricsSnapshot {
    var labeled = self
    for index in labeled.families.indices {
      for sample in labeled.families[index].samples.indices
      where labeled.families[index].samples[sample].labels[LabelSpec.node.name] == nil {
        labeled.families[index].samples[sample].labels[LabelSpec.node.name] = node.text
      }
    }
    return labeled
  }
}
