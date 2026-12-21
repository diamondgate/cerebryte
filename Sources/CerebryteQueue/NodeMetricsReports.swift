import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import Foundation
import Synchronization

/// A worker's newest report, as the coordinator holds it in memory: what it took of the samples, and the exact
/// signed bytes, for a client to verify against its own roster (docs/spec/metrics.md, "Worker reports").
public struct NodeMetricsReport: Equatable, Sendable {
  public let nodeID: String
  public let runID: String
  public let startedAt: Int64
  public let sequence: Int64
  public let collectedAt: Int64
  /// When the coordinator took it, on its own clock.
  public internal(set) var receivedAt: Int64
  /// When the coordinator took it, in whole seconds of its monotonic clock (``JobQueue/elapsedSeconds``): what the
  /// report's age is measured from, which no step of the system clock moves.
  public let receivedElapsed: Int64
  public let samples: [ReportedSample]
  public let encoded: Data

  /// What a body's samples come to: those the catalogue holds, each series once and in the order sent, and how
  /// many were dropped.
  struct Checked: Equatable {
    var kept: [ReportedSample]
    var dropped: Int
  }

  /// The samples of `body` the coordinator takes; the body is refused whole only for its own rules, its times
  /// bounded by its header's `issuedAt`.
  static func checked(_ body: NodeMetricsBody, issuedAt: Int64) throws(JobBodyError) -> Checked {
    try body.validated(issuedAt: issuedAt)
    var seen: Set<SeriesKey> = []
    var kept: [ReportedSample] = []
    for sample in body.samples {
      guard let taken = ReportedSample(name: sample.name, labels: sample.labels, value: sample.value),
        seen.insert(SeriesKey(family: taken.family.name, labels: taken.labels)).inserted
      else { continue }
      kept.append(taken)
    }
    return Checked(kept: kept, dropped: body.samples.count - kept.count)
  }

  private struct SeriesKey: Hashable {
    let family: String
    let labels: [String: String]
  }

  /// Whether this report replaces `held`: any report of another run, since the worker restarted and its clock
  /// may have stepped back, or a later sequence of the same run.
  func supersedes(_ held: NodeMetricsReport) -> Bool {
    runID != held.runID || sequence > held.sequence
  }
}

/// The newest report of each node, capped as a process's series are: at most 64 nodes, and 5 000 samples in all.
struct NodeMetricsReports: Sendable {
  static let maximumNodes = MetricRegistry.maximumNodesPerFamily
  static let maximumSamples = MetricRegistry.maximumSeries

  private(set) var reports: [String: NodeMetricsReport] = [:]

  /// Holds `report` in place of its node's, keeping the samples that fit the caps; returns how many did not. A
  /// node past the 64th takes the place of the report taken longest ago, so one that stopped reporting cannot
  /// keep out one that reports.
  mutating func keep(_ report: NodeMetricsReport) -> Int {
    if reports[report.nodeID] == nil, reports.count >= Self.maximumNodes, let stalest = stalestNode {
      reports[stalest] = nil
    }
    let others = reports.filter { $0.key != report.nodeID }.values.map(\.samples.count).reduce(0, +)
    let room = max(0, Self.maximumSamples - others)
    reports[report.nodeID] = NodeMetricsReport(
      nodeID: report.nodeID, runID: report.runID, startedAt: report.startedAt, sequence: report.sequence,
      collectedAt: report.collectedAt, receivedAt: report.receivedAt, receivedElapsed: report.receivedElapsed,
      samples: Array(report.samples.prefix(room)),
      encoded: report.encoded)
    return max(0, report.samples.count - room)
  }

  /// Takes every report taken after `now`, by a clock that ran ahead, as taken at `now`.
  mutating func bringBack(to now: Int64) {
    for node in reports.keys where reports[node].map({ $0.receivedAt > now }) == true {
      reports[node]?.receivedAt = now
    }
  }

  /// Drops the reports of nodes not in `nodes`, the active nodes of the current roster.
  mutating func retain(_ nodes: Set<String>) {
    reports = reports.filter { nodes.contains($0.key) }
  }

  /// The node whose report was taken longest ago, the lesser id first on a tie.
  private var stalestNode: String? {
    reports.values.min { ($0.receivedAt, $0.nodeID) < ($1.receivedAt, $1.nodeID) }?.nodeID
  }
}

extension JobQueue {
  /// Takes a node's signed `node-metrics` (docs/spec/job-queue.md, "Worker reports"): checked as every node request
  /// is, and authorized by `node.heartbeat`. The same object again is `replayed`; one of the held report's run
  /// no later than it by sequence is `stale_report` and changes nothing, while one of another run replaces it.
  /// The samples the catalog does not hold are dropped and counted. Every report is counted by result, and a
  /// refusal once its signer is known is noticed with its node.
  public nonisolated func reportNodeMetrics(_ encoded: Data) async throws(QueueRejection) {
    do throws(QueueRejection) {
      let request = try gate.check(encoded, as: .nodeMetrics, from: [.node], body: NodeMetricsBody.self)
      do throws(QueueRejection) {
        try await keepNodeMetrics(request)
      } catch {
        notices(.metricsReportRefused(node: request.signer.id, reason: error.reason))
        throw error
      }
      metrics.increment(
        MetricCatalogue.nodeMetricsReportsTotal, labels: [LabelValue(HandlingResult.accepted)])
    } catch {
      metrics.increment(MetricCatalogue.nodeMetricsReportsTotal, labels: [LabelValue(HandlingResult.refused)])
      throw error
    }
  }

  func keepNodeMetrics(_ request: CheckedRequest<NodeMetricsBody>) throws(QueueRejection) {
    let checked = try Self.checkedSamples(of: request.body, issuedAt: request.object.header.issuedAt)
    try requireCheckedUnderCurrentRoster(request)
    guard !request.isRepeat else { throw .object(.replayed) }
    try authorize(.nodeHeartbeat, request, attributes: RequestAttributes())
    let node = request.signer.id
    let body = request.body
    let report = NodeMetricsReport(
      nodeID: node, runID: body.runID, startedAt: body.startedAt, sequence: body.sequence,
      collectedAt: body.collectedAt,
      receivedAt: now, receivedElapsed: elapsedSeconds, samples: checked.kept, encoded: request.encoded)
    if let held = nodeMetrics.withLock({ $0.reports[node] }), !report.supersedes(held) { throw .staleReport }
    guard try accept(request, { _, _ in () }) != nil else { throw .object(.replayed) }
    let (dropped, kept, runChanged) = nodeMetrics.withLock { reports in
      let previousRun = reports.reports[node]?.runID
      let dropped = checked.dropped + reports.keep(report)
      return (dropped, reports.reports[node] != nil, previousRun.map { $0 != report.runID } ?? false)
    }
    guard let id = MetricNodeID(node) else { return }
    if runChanged {
      metrics.increment(MetricCatalogue.nodeMetricsRunChangesTotal, labels: [LabelValue(node: id)])
    }
    if dropped > 0 {
      metrics.increment(
        MetricCatalogue.nodeMetricsSamplesDroppedTotal, by: UInt64(dropped), labels: [LabelValue(node: id)])
    }
    if kept {
      metrics.set(MetricCatalogue.nodeMetricsReportAgeSeconds, to: 0, labels: [LabelValue(node: id)])
    }
  }

  /// One return per branch: no `let` assigned in a `do` with a typed `catch`, which a Swift 6.3 optimizer pass
  /// crashes on.
  private static func checkedSamples(of body: NodeMetricsBody, issuedAt: Int64) throws(QueueRejection)
    -> NodeMetricsReport.Checked
  {
    do {
      return try NodeMetricsReport.checked(body, issuedAt: issuedAt)
    } catch {
      throw QueueRejection(error)
    }
  }

  /// Each node's newest report held.
  var heldNodeMetrics: [String: NodeMetricsReport] { nodeMetrics.withLock { $0.reports } }

  /// The default stale bound: the heartbeat's lost threshold, so a report goes stale as its node is lost.
  public static let defaultNodeMetricsStaleAfter: Int64 = 180
  public static let nodeMetricsStaleAfterRange: ClosedRange<Int64> = 60...3_600

  /// The reports held, by node id, each stale once taken more than ``nodeMetricsStaleAfter`` ago on the monotonic
  /// clock.
  nonisolated func nodeReports() -> [MetricsSnapshot.NodeReport] {
    let now = elapsedSeconds
    let held = nodeMetrics.withLock { $0.reports.values.sorted { $0.nodeID < $1.nodeID } }
    return held.compactMap { report in
      guard let node = MetricNodeID(report.nodeID) else { return nil }
      return MetricsSnapshot.NodeReport(
        nodeID: report.nodeID, startedAt: report.startedAt, sequence: report.sequence,
        receivedAt: report.receivedAt, stale: now - report.receivedElapsed > nodeMetricsStaleAfter,
        families: MetricsSnapshot.families(of: report.samples, node: node))
    }
  }

  /// `snapshot` as the text output carries it: with the series of the fresh reports, unless their export is off.
  public nonisolated func textSnapshot(of snapshot: MetricsSnapshot) -> MetricsSnapshot {
    exportsNodeReports ? snapshot.withFreshReports() : snapshot
  }

  /// The text output's snapshot for the scrape listener, which answers outside any session and checks no grant.
  public nonisolated func scrapeSnapshot(collectedAt: Double) -> MetricsSnapshot {
    var snapshot = metrics.snapshot(collectedAt: collectedAt)
    snapshot.nodes = nodeReports()
    return textSnapshot(of: snapshot)
  }
}
