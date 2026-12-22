import CerebryteCore
import Synchronization

/// The process's metrics: counters, gauges and durations of the compiled catalogue, safe to record from any task.
///
/// A sample whose family, label count or label values do not fit the catalogue is dropped and counted under
/// `metrics_series_dropped_total{family}`. Past 64 distinct nodes in one family, samples count under
/// `node="other"`; past 5 000 series, a new series is not created. Each such sample is counted too.
public final class MetricRegistry: Sendable {
  /// Distinct `node` values one family holds before the rest count under `other`.
  public static let maximumNodesPerFamily = 64
  /// Series one process holds, not counting its own bookkeeping.
  public static let maximumSeries = 5_000

  private struct Key: Hashable {
    let family: String
    let labels: [String]
  }

  private enum Value {
    case counter(UInt64)
    case gauge(Double)
    case summary(count: UInt64, sum: Double)
  }

  private struct State {
    var series: [Key: Value] = [:]
    var nodesByFamily: [String: Set<String>] = [:]
    /// Series that count against ``MetricRegistry/maximumSeries``.
    var cappedSeries = 0
  }

  private let role: ProcessRole
  private let nodeID: MetricNodeID?
  private let startedAt: Double
  private let state = Mutex(State())

  /// `startedAt` is the process's start in Unix seconds.
  public init(role: ProcessRole, nodeID: MetricNodeID?, startedAt: Double) {
    self.role = role
    self.nodeID = nodeID
    self.startedAt = startedAt
    state.withLock { state in
      state.series[Key(family: MetricCatalogue.startTimeSeconds.name, labels: [])] = .gauge(startedAt)
      state.series[Key(family: MetricCatalogue.buildInfo.name, labels: [CerebryteVersion.current])] = .gauge(
        1)
    }
  }

  /// Adds `amount` to a counter, saturating at the largest count.
  public func increment(_ family: MetricFamily, by amount: UInt64 = 1, labels: [LabelValue] = []) {
    record(family, expecting: .counter, labels: labels) { value in
      guard case .counter(let count)? = value else {
        value = .counter(amount)
        return true
      }
      let (sum, overflowed) = count.addingReportingOverflow(amount)
      value = .counter(overflowed ? .max : sum)
      return true
    }
  }

  /// Sets a gauge. A value that is not finite is dropped.
  public func set(_ family: MetricFamily, to number: Double, labels: [LabelValue] = []) {
    guard number.isFinite else { return drop(family) }
    record(family, expecting: .gauge, labels: labels) {
      $0 = .gauge(number)
      return true
    }
  }

  /// Adds one observation of a duration, in seconds. A value that is negative or not finite is dropped.
  public func observe(_ family: MetricFamily, seconds: Double, labels: [LabelValue] = []) {
    guard seconds.isFinite, seconds >= 0 else { return drop(family) }
    record(family, expecting: .summary, labels: labels) { value in
      guard case .summary(let count, let sum)? = value else {
        value = .summary(count: 1, sum: seconds)
        return true
      }
      let total = sum + seconds
      guard total.isFinite else { return false }
      value = .summary(count: count &+ 1, sum: total)
      return true
    }
  }

  /// Drops the series, and the slots, of every node not in `nodes`, the nodes of the current roster: a node that
  /// left it takes none of the 64 slots a family holds. Samples already counted under `other` stay.
  public func retainNodes(_ nodes: Set<MetricNodeID>) {
    let kept = Set(nodes.map(\.text))
    state.withLock { state in
      for family in MetricCatalogue.all {
        guard let index = family.labels.firstIndex(where: \.isNode) else { continue }
        let removed = state.series.keys.filter {
          $0.family == family.name && $0.labels[index] != MetricNodeID.overflow.text
            && !kept.contains($0.labels[index])
        }
        for key in removed { state.series[key] = nil }
        state.cappedSeries -= removed.count
        state.nodesByFamily[family.name]?.formIntersection(kept)
      }
    }
  }

  /// Removes every series of a gauge, for a value that has become unknown rather than zero.
  public func clear(_ family: MetricFamily) {
    guard family.kind == .gauge, !Self.registryOwned.contains(family.name) else { return }
    state.withLock { state in
      let removed = state.series.keys.filter { $0.family == family.name }
      for key in removed { state.series[key] = nil }
      state.cappedSeries -= removed.count
      if family.labels.contains(where: \.isNode) { state.nodesByFamily[family.name] = nil }
    }
  }

  /// Removes one series of a gauge, for a value that has become unknown rather than zero. Its node keeps its slot.
  /// A node past the family's 64 has no series of its own: what it wrote under `other` stays, since that series
  /// holds whichever such node wrote last.
  public func clear(_ family: MetricFamily, labels: [LabelValue]) {
    guard family.kind == .gauge, !Self.registryOwned.contains(family.name),
      let values = Self.checked(labels, against: family)
    else { return }
    state.withLock { state in
      if state.series.removeValue(forKey: Key(family: family.name, labels: values)) != nil {
        state.cappedSeries -= 1
      }
    }
  }

  /// A copy of every series, with the series count refreshed, in a fixed order: families by exported name and
  /// samples by their label values. `collectedAt` is Unix seconds.
  public func snapshot(collectedAt: Double) -> MetricsSnapshot {
    let (series, capped) = state.withLock { ($0.series, $0.cappedSeries) }
    let seriesGauge = Key(family: MetricCatalogue.metricsSeries.name, labels: [])
    var ordered = series.sorted { $0.key.labels.lexicographicallyPrecedes($1.key.labels) }
    ordered.append((seriesGauge, .gauge(Double(capped))))
    var samples: [String: [MetricsSnapshot.Sample]] = [:]
    for (key, value) in ordered {
      guard let family = MetricCatalogue.family(named: key.family) else { continue }
      let labels = Dictionary(uniqueKeysWithValues: zip(family.labels.map(\.name), key.labels))
      switch value {
      case .counter(let count):
        samples[key.family, default: []].append(.init(labels: labels, value: Double(count)))
      case .gauge(let number): samples[key.family, default: []].append(.init(labels: labels, value: number))
      case .summary(let count, let sum):
        samples[key.family, default: []].append(.init(labels: labels, count: count, sum: sum))
      }
    }
    let families = MetricCatalogue.all.sorted { $0.exportedName < $1.exportedName }.compactMap {
      family -> MetricsSnapshot.Family? in
      guard let found = samples[family.name] else { return nil }
      return MetricsSnapshot.Family(
        name: family.exportedName, type: family.kind, help: family.help,
        unit: family.unit == .none ? nil : family.unit.rawValue, samples: found)
    }
    return MetricsSnapshot(
      process: .init(
        role: role, nodeID: nodeID?.text, version: CerebryteVersion.current, startedAt: startedAt,
        collectedAt: collectedAt),
      families: families)
  }

  /// The node values a family holds a slot for. Read by tests, which cannot see a slot that has no series.
  func heldNodes(in family: MetricFamily) -> Set<String> {
    state.withLock { $0.nodesByFamily[family.name] ?? [] }
  }

  private func drop(_ family: MetricFamily) {
    state.withLock { Self.countDropped(family, in: &$0) }
  }

  /// `update` changes the series' value and returns false to refuse the sample, which then counts as dropped.
  private func record(
    _ family: MetricFamily, expecting kind: MetricKind, labels: [LabelValue], update: (inout Value?) -> Bool
  ) {
    state.withLock { state in
      guard family.kind == kind, !Self.registryOwned.contains(family.name),
        let accepted = Self.checked(labels, against: family)
      else { return Self.countDropped(family, in: &state) }
      var values = accepted
      var newNode: String?
      var movedToOther = false
      if let index = family.labels.firstIndex(where: \.isNode) {
        let known = state.nodesByFamily[family.name, default: []]
        if !known.contains(values[index]) {
          if known.count < Self.maximumNodesPerFamily {
            newNode = values[index]
          } else {
            values[index] = MetricNodeID.overflow.text
            movedToOther = true
          }
        }
      }
      let key = Key(family: family.name, labels: values)
      var value = state.series[key]
      let isNewSeries = value == nil
      guard update(&value) else { return Self.countDropped(family, in: &state) }
      if isNewSeries {
        guard state.cappedSeries < Self.maximumSeries else { return Self.countDropped(family, in: &state) }
        state.cappedSeries += 1
      }
      // A node takes its slot only once its series exists, so a refused sample holds none.
      if let newNode { state.nodesByFamily[family.name, default: []].insert(newNode) }
      state.series[key] = value
      if movedToOther { Self.countDropped(family, in: &state) }
    }
  }

  /// The families the registry writes itself, which no caller may record.
  private static let registryOwned: Set<String> = [
    MetricCatalogue.startTimeSeconds.name, MetricCatalogue.buildInfo.name, MetricCatalogue.metricsSeries.name,
    MetricCatalogue.metricsSeriesDroppedTotal.name,
  ]

  /// The label values as text if they fit the family's labels, in order.
  private static func checked(_ labels: [LabelValue], against family: MetricFamily) -> [String]? {
    guard labels.count == family.labels.count else { return nil }
    for (value, spec) in zip(labels, family.labels) {
      switch (spec.domain, value.kind) {
      case (.values(let allowed), .enumeration) where allowed.contains(value.text): continue
      case (.node, .node): continue
      case (.family, .family) where MetricCatalogue.family(named: value.text) != nil: continue
      default: return nil
      }
    }
    return labels.map(\.text)
  }

  /// Counts a sample dropped or moved. The counter is bookkeeping: it has one series per family and sits
  /// outside the series cap, so a full registry can still say what it dropped.
  private static func countDropped(_ family: MetricFamily, in state: inout State) {
    let key = Key(family: MetricCatalogue.metricsSeriesDroppedTotal.name, labels: [family.name])
    if case .counter(let count)? = state.series[key] {
      state.series[key] = .counter(count &+ 1)
    } else {
      state.series[key] = .counter(1)
    }
  }
}
