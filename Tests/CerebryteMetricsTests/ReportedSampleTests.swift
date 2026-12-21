import Testing

@testable import CerebryteMetrics

/// A worker's report is untrusted input: a sample is taken only as a family of the catalogue's worker section, with
/// exactly its labels and each value one of its compiled set (docs/spec/metrics.md, "Worker reports").
@Suite(.timeLimit(.minutes(1)))
struct ReportedSampleTests {
  @Test(.timeLimit(.minutes(1))) func aWorkerSampleOfTheCatalogueIsTaken() throws {
    let labels = ["result": "refused", "reason": "stale_offer"]
    let sample = try #require(ReportedSample(name: "worker_offers_total", labels: labels, value: 3))
    #expect(sample.family == MetricCatalogue.workerOffersTotal)
    #expect(sample.labels == ["result": "refused", "reason": "stale_offer"])
    #expect(sample.value == 3)
    #expect(ReportedSample(name: "worker_attempts_running", labels: [:], value: 0) != nil)
  }

  @Test(.timeLimit(.minutes(1))) func theReportedFamiliesAreTheWorkerSection() {
    #expect(MetricCatalogue.reported.map(\.name).allSatisfy { $0.hasPrefix("worker_") })
    #expect(
      Set(MetricCatalogue.reported.map(\.name))
        == Set(MetricCatalogue.all.map(\.name).filter { $0.hasPrefix("worker_") }))
  }

  /// Nothing a report carries becomes a name or a label value: an unknown name, a coordinator family, a label
  /// missing, extra or renamed, a value outside its set, or a negative value is not taken.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ("worker_jobs_stolen_total", [:], 1),
      ("queue_jobs", ["state": "queued"], 1),
      ("cerebryte_worker_attempts_running", [:], 1),
      ("metrics_series_dropped_total", ["family": "worker_offers_total"], 1),
      ("worker_offers_total", ["result": "admitted"], 1),
      ("worker_offers_total", ["result": "admitted", "reason": "none", "node": "mac-2"], 1),
      ("worker_offers_total", ["result": "admitted", "reasons": "none"], 1),
      ("worker_offers_total", ["result": "admitted", "reason": "job 1234"], 1),
      ("worker_memory_pressure_events_total", ["level": "WARNING"], 1),
      ("worker_attempts_running", ["node": "mac-2"], 1),
      ("worker_attempts_running", [:], -1),
    ] as [(String, [String: String], Int64)])
  func aSampleOutsideTheCatalogueIsNotTaken(name: String, labels: [String: String], value: Int64) {
    #expect(ReportedSample(name: name, labels: labels, value: value) == nil)
  }

  /// A report's samples as families: each family once, by exported name, every sample labeled with the node.
  @Test(.timeLimit(.minutes(1))) func reportedSamplesBecomeFamiliesLabeledWithTheirNode() throws {
    let node = try #require(MetricNodeID("mac-1"))
    let offers = "worker_offers_total"
    let samples = try [
      ReportedSample(name: offers, labels: ["result": "refused", "reason": "stale_offer"], value: 2),
      ReportedSample(name: "worker_attempts_running", labels: [:], value: 1),
      ReportedSample(name: offers, labels: ["result": "admitted", "reason": "none"], value: 5),
    ].map { try #require($0) }
    let families = MetricsSnapshot.families(of: samples, node: node)
    #expect(families.map(\.name) == ["cerebryte_worker_attempts_running", "cerebryte_worker_offers_total"])
    #expect(families.first?.type == .gauge)
    #expect(
      families.last?.samples == [
        .init(labels: ["node": "mac-1", "result": "admitted", "reason": "none"], value: 5),
        .init(labels: ["node": "mac-1", "result": "refused", "reason": "stale_offer"], value: 2),
      ])
  }
}
