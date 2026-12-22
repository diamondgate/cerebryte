import Foundation
import Testing

@testable import CerebryteMetrics

private func node(_ text: String) -> LabelValue {
  guard let id = MetricNodeID(text) else { preconditionFailure("not a node id: \(text)") }
  return LabelValue(node: id)
}

private func registry() -> MetricRegistry {
  MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
}

private extension MetricsSnapshot {
  func samples(of family: MetricFamily) -> [Sample] {
    families.first { $0.name == family.exportedName }?.samples ?? []
  }

  func value(of family: MetricFamily, _ labels: [String: String] = [:]) -> Double? {
    samples(of: family).first { $0.labels == labels }?.value
  }

  func dropped(_ family: MetricFamily) -> Double {
    value(of: MetricCatalogue.metricsSeriesDroppedTotal, ["family": family.name]) ?? 0
  }

  var seriesCount: Int { Int(value(of: MetricCatalogue.metricsSeries) ?? -1) }
}

@Suite(.timeLimit(.minutes(1)))
struct MetricRegistryTests {
  @Test(.timeLimit(.minutes(1))) func countersGaugesAndDurationsRecord() {
    let registry = registry()
    registry.increment(MetricCatalogue.replayRejectsTotal)
    registry.increment(MetricCatalogue.replayRejectsTotal, by: 4)
    registry.set(MetricCatalogue.sessionsActive, to: 7)
    registry.set(MetricCatalogue.sessionsActive, to: 5)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: 0.25)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: 0.75)
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.value(of: MetricCatalogue.replayRejectsTotal) == 5)
    #expect(snapshot.value(of: MetricCatalogue.sessionsActive) == 5)
    let duration = snapshot.samples(of: MetricCatalogue.handshakeSeconds).first
    #expect(duration?.count == 2)
    #expect(duration?.sum == 1)
  }

  @Test(.timeLimit(.minutes(1))) func labelsSplitSeries() {
    let registry = registry()
    registry.increment(MetricCatalogue.handshakesTotal, labels: [LabelValue(HandshakeResult.opened)])
    registry.increment(MetricCatalogue.handshakesTotal, labels: [LabelValue(HandshakeResult.opened)])
    registry.increment(MetricCatalogue.handshakesTotal, labels: [LabelValue(HandshakeResult.refused)])
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.value(of: MetricCatalogue.handshakesTotal, ["result": "opened"]) == 2)
    #expect(snapshot.value(of: MetricCatalogue.handshakesTotal, ["result": "refused"]) == 1)
  }

  @Test(.timeLimit(.minutes(1))) func theRegistryWritesItsStartTimeBuildInfoAndSeriesCount() {
    let snapshot = registry().snapshot(collectedAt: 1_700_000_050)
    #expect(snapshot.value(of: MetricCatalogue.startTimeSeconds) == 1_700_000_000)
    #expect(snapshot.samples(of: MetricCatalogue.buildInfo).map(\.value) == [1])
    #expect(snapshot.samples(of: MetricCatalogue.buildInfo).first?.labels["version"] != nil)
    #expect(snapshot.seriesCount == 0)
    #expect(snapshot.process.startedAt == 1_700_000_000)
    #expect(snapshot.process.collectedAt == 1_700_000_050)
  }

  @Test(.timeLimit(.minutes(1))) func callersCannotWriteTheRegistrysOwnFamilies() {
    let registry = registry()
    registry.set(MetricCatalogue.startTimeSeconds, to: 5)
    registry.set(MetricCatalogue.metricsSeries, to: 99)
    registry.increment(MetricCatalogue.metricsSeriesDroppedTotal)
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.value(of: MetricCatalogue.startTimeSeconds) == 1_700_000_000)
    #expect(snapshot.seriesCount == 0)
    #expect(snapshot.dropped(MetricCatalogue.startTimeSeconds) == 1)
  }

  @Test(.timeLimit(.minutes(1))) func aSampleThatDoesNotFitItsFamilyIsDroppedAndCounted() {
    let registry = registry()
    registry.set(MetricCatalogue.queueJobs, to: 1)  // a label is missing
    // Not an open state
    registry.set(MetricCatalogue.queueJobs, to: 1, labels: [LabelValue(JobStateLabel.succeeded)])
    registry.increment(MetricCatalogue.sessionsActive)  // a gauge is not a counter
    registry.set(MetricCatalogue.replayRejectsTotal, to: 1)  // a counter is not a gauge
    // Extra label
    registry.set(MetricCatalogue.sessionsActive, to: 1, labels: [LabelValue(HandshakeResult.opened)])
    // Not a node
    registry.set(MetricCatalogue.nodeHeartbeatAgeSeconds, to: 1, labels: [LabelValue(Reason.expired)])
    // A node where a state belongs
    registry.set(MetricCatalogue.queueJobs, to: 1, labels: [node("worker-1")])
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.dropped(MetricCatalogue.queueJobs) == 3)
    #expect(snapshot.dropped(MetricCatalogue.sessionsActive) == 2)
    #expect(snapshot.dropped(MetricCatalogue.replayRejectsTotal) == 1)
    #expect(snapshot.dropped(MetricCatalogue.nodeHeartbeatAgeSeconds) == 1)
    #expect(snapshot.seriesCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) func aValueThatIsNotFiniteOrNegativeIsDropped() {
    let registry = registry()
    registry.set(MetricCatalogue.sessionsActive, to: .nan)
    registry.set(MetricCatalogue.sessionsActive, to: .infinity)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: -1)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: .nan)
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.dropped(MetricCatalogue.sessionsActive) == 2)
    #expect(snapshot.dropped(MetricCatalogue.handshakeSeconds) == 2)
    #expect(snapshot.seriesCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) func aCounterSaturatesInsteadOfWrapping() {
    let registry = registry()
    registry.increment(MetricCatalogue.replayRejectsTotal, by: .max)
    registry.increment(MetricCatalogue.replayRejectsTotal, by: 5)
    #expect(
      registry.snapshot(collectedAt: 1).value(of: MetricCatalogue.replayRejectsTotal) == Double(UInt64.max))
  }

  @Test(.timeLimit(.minutes(1))) func aFamilyHoldsAtMost64DistinctNodesAndTheRestCountUnderOther() {
    let registry = registry()
    let extra = 6
    for index in 0..<(MetricRegistry.maximumNodesPerFamily + extra) {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(index)")])
    }
    var snapshot = registry.snapshot(collectedAt: 1)
    let samples = snapshot.samples(of: MetricCatalogue.nodeOffersLapsedTotal)
    #expect(samples.count == MetricRegistry.maximumNodesPerFamily + 1)
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "other"]) == Double(extra))
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "worker-0"]) == 1)
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "worker-70"]) == nil)

    registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-0")])
    registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-69")])
    snapshot = registry.snapshot(collectedAt: 2)
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "worker-0"]) == 2)
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "other"]) == Double(extra + 1))
  }

  @Test(.timeLimit(.minutes(1))) func everyOverflowIsCounted() {
    let registry = registry()
    for index in 0..<(MetricRegistry.maximumNodesPerFamily + 6) {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(index)")])
    }
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.dropped(MetricCatalogue.nodeOffersLapsedTotal) == 6)
    #expect(snapshot.dropped(MetricCatalogue.nodeExclusionsTotal) == 0)
  }

  @Test(.timeLimit(.minutes(1))) func theNodeCapIsPerFamily() {
    let registry = registry()
    for index in 0..<MetricRegistry.maximumNodesPerFamily {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("a-\(index)")])
    }
    registry.increment(MetricCatalogue.nodeExclusionsTotal, labels: [node("b-0")])
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.value(of: MetricCatalogue.nodeExclusionsTotal, ["node": "b-0"]) == 1)
    #expect(snapshot.dropped(MetricCatalogue.nodeExclusionsTotal) == 0)
  }

  @Test(.timeLimit(.minutes(1))) func aProcessHoldsAtMost5000SeriesAndCountsWhatItRefuses() {
    let registry = registry()
    let reasons = Reason.allCases
    var attempted = 0
    for index in 0..<MetricRegistry.maximumNodesPerFamily {
      for reason in reasons {
        attempted += 1
        registry.increment(
          MetricCatalogue.nodeProtocolViolationsTotal, labels: [node("worker-\(index)"), LabelValue(reason)])
      }
    }
    #expect(attempted > MetricRegistry.maximumSeries)
    var snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.seriesCount == MetricRegistry.maximumSeries)
    #expect(
      snapshot.dropped(MetricCatalogue.nodeProtocolViolationsTotal)
        == Double(attempted - MetricRegistry.maximumSeries))

    registry.increment(
      MetricCatalogue.nodeProtocolViolationsTotal, labels: [node("worker-0"), LabelValue(Reason.none)])
    registry.set(MetricCatalogue.sessionsActive, to: 1)
    snapshot = registry.snapshot(collectedAt: 2)
    #expect(
      snapshot.value(of: MetricCatalogue.nodeProtocolViolationsTotal, ["node": "worker-0", "reason": "none"])
        == 2)
    #expect(snapshot.value(of: MetricCatalogue.sessionsActive) == nil)
    #expect(snapshot.dropped(MetricCatalogue.sessionsActive) == 1)
    #expect(snapshot.seriesCount == MetricRegistry.maximumSeries)
  }

  @Test(.timeLimit(.minutes(1))) func theSameRecordsInAnyOrderGiveTheSameBytes() throws {
    var records: [(MetricRegistry) -> Void] = []
    for index in 0..<12 {
      records.append {
        $0.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(index)")])
      }
    }
    for band in BandLabel.allCases {
      records.append { $0.set(MetricCatalogue.queueOldestWaitSeconds, to: 2, labels: [LabelValue(band)]) }
    }
    records.append { $0.observe(MetricCatalogue.handshakeSeconds, seconds: 0.5) }
    var generator = SeededGenerator(seed: 7)
    var encodings: Set<Data> = []
    var texts: Set<String> = []
    for _ in 0..<12 {
      let registry = registry()
      for record in records.shuffled(using: &generator) { record(registry) }
      let snapshot = registry.snapshot(collectedAt: 1)
      encodings.insert(try JSONMetricsEncoder.encode(snapshot))
      texts.insert(PrometheusTextEncoder.encode(snapshot))
    }
    #expect(encodings.count == 1)
    #expect(texts.count == 1)
  }

  /// One series of a gauge cleared, for one node whose value has become unknown; its other series stay.
  @Test(.timeLimit(.minutes(1))) func aGaugesSeriesIsClearedAlone() {
    let registry = registry()
    for name in ["worker-1", "worker-2"] {
      registry.set(MetricCatalogue.nodeClockOffsetSeconds, to: 1, labels: [node(name)])
    }
    registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-1")])
    registry.clear(MetricCatalogue.nodeClockOffsetSeconds, labels: [node("worker-1")])
    registry.clear(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-1")])
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.value(of: MetricCatalogue.nodeClockOffsetSeconds, ["node": "worker-1"]) == nil)
    #expect(snapshot.value(of: MetricCatalogue.nodeClockOffsetSeconds, ["node": "worker-2"]) == 1)
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "worker-1"]) == 1)
    #expect(snapshot.seriesCount == 2)
  }

  @Test(.timeLimit(.minutes(1))) func retainingNodesDropsTheSeriesAndSlotsOfAnyOtherNode() {
    let registry = registry()
    for name in ["worker-1", "worker-2", "worker-3"] {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node(name)])
      registry.set(MetricCatalogue.nodeCapacityCpuMillis, to: 4000, labels: [node(name)])
    }
    registry.increment(
      MetricCatalogue.nodeProtocolViolationsTotal, labels: [node("worker-3"), LabelValue(Reason.notOwn)])
    let kept = ["worker-1", "worker-2"].compactMap(MetricNodeID.init)
    registry.retainNodes(Set(kept))
    let snapshot = registry.snapshot(collectedAt: 1)
    let lapsedNodes: [String] = snapshot.samples(of: MetricCatalogue.nodeOffersLapsedTotal)
      .compactMap { $0.labels["node"] }
      .sorted()
    #expect(lapsedNodes == ["worker-1", "worker-2"])
    #expect(snapshot.value(of: MetricCatalogue.nodeCapacityCpuMillis, ["node": "worker-3"]) == nil)
    #expect(snapshot.samples(of: MetricCatalogue.nodeProtocolViolationsTotal).isEmpty)
    #expect(registry.heldNodes(in: MetricCatalogue.nodeOffersLapsedTotal) == ["worker-1", "worker-2"])
    #expect(snapshot.seriesCount == 4)
  }

  @Test(.timeLimit(.minutes(1))) func aNodeLeavingTheRosterFreesItsSlotForAnother() {
    let registry = registry()
    for index in 0..<MetricRegistry.maximumNodesPerFamily {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(index)")])
    }
    registry.retainNodes(
      Set((1..<MetricRegistry.maximumNodesPerFamily).compactMap { MetricNodeID("worker-\($0)") }))
    registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-new")])
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "worker-new"]) == 1)
    #expect(snapshot.value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "other"]) == nil)
    #expect(snapshot.dropped(MetricCatalogue.nodeOffersLapsedTotal) == 0)
  }

  @Test(.timeLimit(.minutes(1))) func retainingNodesKeepsWhatFellUnderOther() {
    let registry = registry()
    for index in 0...MetricRegistry.maximumNodesPerFamily {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(index)")])
    }
    registry.retainNodes([])
    #expect(
      registry.snapshot(collectedAt: 1).value(of: MetricCatalogue.nodeOffersLapsedTotal, ["node": "other"])
        == 1)
  }

  @Test(.timeLimit(.minutes(1))) func aNodeTheSeriesCapRefusesTakesNoSlot() {
    let registry = registry()
    fillTheSeriesCap(registry)
    for index in 0..<(MetricRegistry.maximumNodesPerFamily + 6) {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(index)")])
    }
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(registry.heldNodes(in: MetricCatalogue.nodeOffersLapsedTotal).isEmpty)
    #expect(snapshot.samples(of: MetricCatalogue.nodeOffersLapsedTotal).isEmpty)
    #expect(
      snapshot.dropped(MetricCatalogue.nodeOffersLapsedTotal)
        == Double(MetricRegistry.maximumNodesPerFamily + 6))
  }

  @Test(.timeLimit(.minutes(1))) func aSampleMovedToOtherAndRefusedAtTheSeriesCapCountsOnce() {
    let registry = registry()
    for index in 0..<MetricRegistry.maximumNodesPerFamily {
      registry.increment(
        MetricCatalogue.nodeProtocolViolationsTotal,
        labels: [node("worker-\(index)"), LabelValue(Reason.none)])
    }
    fillTheSeriesCap(registry)
    let before = registry.snapshot(collectedAt: 1).dropped(MetricCatalogue.nodeProtocolViolationsTotal)
    registry.increment(
      MetricCatalogue.nodeProtocolViolationsTotal, labels: [node("late"), LabelValue(Reason.expired)])
    let snapshot = registry.snapshot(collectedAt: 2)
    #expect(snapshot.dropped(MetricCatalogue.nodeProtocolViolationsTotal) == before + 1)
    #expect(
      snapshot.value(of: MetricCatalogue.nodeProtocolViolationsTotal, ["node": "other", "reason": "expired"])
        == nil)
  }

  @Test(.timeLimit(.minutes(1))) func aSampleMovedToOtherAndAcceptedCountsOnce() {
    let registry = registry()
    for index in 0..<(MetricRegistry.maximumNodesPerFamily + 1) {
      registry.increment(MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(index)")])
    }
    #expect(registry.snapshot(collectedAt: 1).dropped(MetricCatalogue.nodeOffersLapsedTotal) == 1)
  }

  @Test(.timeLimit(.minutes(1))) func aDurationWhoseSumOverflowsIsDroppedAndTheEncodingStillWorks() throws {
    let registry = registry()
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: .greatestFiniteMagnitude)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: .greatestFiniteMagnitude)
    let snapshot = registry.snapshot(collectedAt: 1)
    let sample = snapshot.samples(of: MetricCatalogue.handshakeSeconds).first
    #expect(sample?.count == 1)
    #expect(sample?.sum == .greatestFiniteMagnitude)
    #expect(snapshot.dropped(MetricCatalogue.handshakeSeconds) == 1)
    _ = try JSONMetricsEncoder.encode(snapshot)
  }

  @Test(.timeLimit(.minutes(1))) func aFirstObservationThatOverflowsStartsNoSeries() {
    let registry = registry()
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: .infinity)
    #expect(registry.snapshot(collectedAt: 1).seriesCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) func manyTasksIncrementingGiveTheirSum() async {
    let registry = registry()
    let tasks = 64
    let perTask = 2_000
    await withTaskGroup(of: Void.self) { group in
      for task in 0..<tasks {
        group.addTask {
          for _ in 0..<perTask {
            registry.increment(MetricCatalogue.replayRejectsTotal)
            registry.increment(
              MetricCatalogue.nodeOffersLapsedTotal, labels: [node("worker-\(task % 8)")])
          }
        }
      }
    }
    let snapshot = registry.snapshot(collectedAt: 1)
    #expect(snapshot.value(of: MetricCatalogue.replayRejectsTotal) == Double(tasks * perTask))
    let lapsed = snapshot.samples(of: MetricCatalogue.nodeOffersLapsedTotal)
    #expect(lapsed.count == 8)
    #expect(lapsed.compactMap(\.value).reduce(0, +) == Double(tasks * perTask))
  }

  @Test(.timeLimit(.minutes(1))) func anySequenceOfIncrementsFromManyTasksYieldsTheirSum() async {
    for seed in 1...5 {
      let registry = registry()
      let amounts = (0..<32).map { task in
        var state = UInt64(seed * 1_000 + task)
        return (0..<200).map { _ -> UInt64 in
          state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
          return (state >> 33) % 50
        }
      }
      await withTaskGroup(of: Void.self) { group in
        for task in amounts {
          group.addTask {
            for amount in task { registry.increment(MetricCatalogue.replayRejectsTotal, by: amount) }
          }
        }
      }
      let expected = amounts.joined().reduce(0, +)
      #expect(
        registry.snapshot(collectedAt: 1).value(of: MetricCatalogue.replayRejectsTotal) == Double(expected))
    }
  }

  @Test(.timeLimit(.minutes(1))) func readingWhileWritingNeverTearsASample() async {
    let registry = registry()
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<8 {
        group.addTask {
          for step in 0..<500 {
            registry.observe(MetricCatalogue.handshakeSeconds, seconds: Double(step % 3))
          }
        }
      }
      group.addTask {
        for _ in 0..<200 {
          for sample in registry.snapshot(collectedAt: 1).samples(of: MetricCatalogue.handshakeSeconds) {
            #expect((sample.sum ?? 0) <= Double(2 * (sample.count ?? 0)))
          }
        }
      }
    }
    #expect(
      registry.snapshot(collectedAt: 1).samples(of: MetricCatalogue.handshakeSeconds).first?.count == 4_000)
  }
}

/// Records enough series in other families that the process is at its series cap.
private func fillTheSeriesCap(_ registry: MetricRegistry) {
  for operation in OperationLabel.allCases {
    for reason in Reason.allCases {
      registry.increment(
        MetricCatalogue.queueRejectionsTotal, labels: [LabelValue(operation), LabelValue(reason)])
    }
  }
  for verifier in VerifierLabel.allCases {
    for permission in PermissionLabel.allCases {
      for result in DecisionResult.allCases {
        for reason in Reason.allCases {
          registry.increment(
            MetricCatalogue.authzDecisionsTotal,
            labels: [LabelValue(verifier), LabelValue(permission), LabelValue(result), LabelValue(reason)])
        }
      }
    }
  }
}

/// A repeatable shuffle.
private struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state
  }
}
