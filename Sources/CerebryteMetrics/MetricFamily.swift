/// What a family records.
public enum MetricKind: String, Sendable {
  /// A count that only rises, and starts at zero when the process starts.
  case counter
  /// A value that moves both ways.
  case gauge
  /// Durations as a count and a sum, with no buckets.
  case summary
}

/// The unit of a family's value, which its name must say.
public enum MetricUnit: String, Sendable {
  case none, seconds, bytes, millis
}

/// One metric of the compiled catalogue. Only the catalogue makes them, so nothing is created at run time.
public struct MetricFamily: Hashable, Sendable {
  /// The namespace every exported name carries.
  public static let namespace = "cerebryte_"

  /// The name without the namespace, as `docs/operations.md` spells it.
  public let name: String
  public let kind: MetricKind
  public let help: String
  public let unit: MetricUnit
  public let labels: [LabelSpec]

  /// The name a scraper sees.
  public var exportedName: String { Self.namespace + name }

  init(_ name: String, _ kind: MetricKind, unit: MetricUnit = .none, _ help: String, labels: [LabelSpec] = [])
  {
    self.name = name
    self.kind = kind
    self.help = help
    self.unit = unit
    self.labels = labels
  }

  public static func == (lhs: MetricFamily, rhs: MetricFamily) -> Bool { lhs.name == rhs.name }

  public func hash(into hasher: inout Hasher) { hasher.combine(name) }
}
