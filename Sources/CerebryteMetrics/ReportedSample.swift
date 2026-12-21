/// One sample of a worker's report, taken only as the catalogue allows it: a family of the worker section, exactly
/// its labels, each value one of its compiled set, and a value that is not negative. A report is untrusted input,
/// so no string it carries becomes a name or a label value unless it is already one.
public struct ReportedSample: Equatable, Sendable {
  public let family: MetricFamily
  /// Every label of the family, by name.
  public let labels: [String: String]
  public let value: Int64

  /// Nil for anything the catalogue does not hold. A label whose values are node ids or family names is never
  /// taken from a report: the coordinator names the node itself.
  public init?(name: String, labels: [String: String], value: Int64) {
    guard value >= 0, let family = MetricCatalogue.reported.first(where: { $0.name == name }),
      labels.count == family.labels.count
    else { return nil }
    for spec in family.labels {
      guard case .values(let allowed) = spec.domain, let given = labels[spec.name], allowed.contains(given)
      else {
        return nil
      }
    }
    self.family = family
    self.labels = labels
    self.value = value
  }
}

extension MetricsSnapshot {
  /// `samples` as families of a snapshot, every sample labeled with `node`: in the registry's order, families by
  /// exported name and samples by their label values.
  public static func families(of samples: [ReportedSample], node: MetricNodeID) -> [Family] {
    let byFamily = Dictionary(grouping: samples, by: \.family)
    return byFamily.keys.sorted { $0.exportedName < $1.exportedName }.map { family in
      let ordered = (byFamily[family] ?? []).map { sample in
        (key: family.labels.map { sample.labels[$0.name] ?? "" }, sample: sample)
      }.sorted { $0.key.lexicographicallyPrecedes($1.key) }
      return Family(
        name: family.exportedName, type: family.kind, help: family.help,
        unit: family.unit == .none ? nil : family.unit.rawValue,
        samples: ordered.map { entry in
          var labels = entry.sample.labels
          labels[LabelSpec.node.name] = node.text
          return Sample(labels: labels, value: Double(entry.sample.value))
        })
    }
  }
}
