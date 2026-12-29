import Foundation

/// The process a snapshot describes.
public enum ProcessRole: String, Codable, Sendable {
  case coordinator, worker
  /// A conversational client, whose registry stays in its own process (docs/spec/metrics.md).
  case client
  /// A model gateway, whose registry stays in its own process until it is exported (docs/spec/metrics.md, "Gateway").
  case gateway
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

  /// A node's newest report as the coordinator holds it (docs/spec/metrics.md, "Worker reports").
  public struct NodeReport: Codable, Equatable, Sendable {
    public var nodeID: String
    /// The worker's start, Unix seconds, as it signed it.
    public var startedAt: Int64
    public var sequence: Int64
    /// When the coordinator took it, Unix seconds on its own clock.
    public var receivedAt: Int64
    /// Taken longer ago than the coordinator's stale bound: its series are left out of the text output.
    public var stale: Bool
    /// Its samples, each labeled with its node.
    public var families: [Family]

    public init(
      nodeID: String, startedAt: Int64, sequence: Int64, receivedAt: Int64, stale: Bool, families: [Family]
    ) {
      self.nodeID = nodeID
      self.startedAt = startedAt
      self.sequence = sequence
      self.receivedAt = receivedAt
      self.stale = stale
      self.families = families
    }

    enum CodingKeys: String, CodingKey {
      case sequence, stale, families
      case nodeID = "node_id"
      case startedAt = "started_at"
      case receivedAt = "received_at"
    }
  }

  public var process: Process
  public var families: [Family]
  /// The coordinator's: every report it holds, by node id. Nil in a registry's own snapshot.
  public var nodes: [NodeReport]?

  public init(process: Process, families: [Family], nodes: [NodeReport]? = nil) {
    self.process = process
    self.families = families
    self.nodes = nodes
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

extension MetricsSnapshot {
  /// The same snapshot with the series of each report not stale among its families, a family the reports share
  /// once, with all their samples: what the coordinator's text output carries.
  public func withFreshReports() -> MetricsSnapshot {
    var merged = Dictionary(uniqueKeysWithValues: families.map { ($0.name, $0) })
    for report in nodes ?? [] where !report.stale {
      for family in report.families {
        if merged[family.name] == nil {
          merged[family.name] = Family(
            name: family.name, type: family.type, help: family.help, unit: family.unit, samples: [])
        }
        merged[family.name]?.samples.append(contentsOf: family.samples)
      }
    }
    var exported = self
    exported.families = merged.values.sorted { $0.name < $1.name }
    return exported
  }
}
