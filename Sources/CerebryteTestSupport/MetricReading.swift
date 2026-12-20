import CerebryteMetrics

extension MetricRegistry {
  /// A coordinator's registry, for a test that has no use for the one it would be given.
  public static func forTests() -> MetricRegistry {
    MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)
  }

  /// The value of the series of `family` with exactly these labels, or nil when it holds none.
  public func value(_ family: MetricFamily, _ labels: [String: String] = [:]) -> Double? {
    series(family)[labels]
  }

  /// Every series of `family` by its labels, for a counter or a gauge.
  public func series(_ family: MetricFamily) -> [[String: String]: Double] {
    let samples = snapshot(collectedAt: 0).families.first { $0.name == family.exportedName }?.samples ?? []
    return Dictionary(
      uniqueKeysWithValues: samples.compactMap { sample in sample.value.map { (sample.labels, $0) } })
  }

  /// How many durations of a `summary` family were observed, and their sum in seconds.
  public func observations(_ family: MetricFamily) -> (count: UInt64, sum: Double) {
    let sample = snapshot(collectedAt: 0).families.first { $0.name == family.exportedName }?.samples.first
    return (sample?.count ?? 0, sample?.sum ?? 0)
  }
}
