import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import Foundation

// The worker's reports to the coordinator (docs/spec/worker.md, "Metrics reports"): its totals since it started,
// signed as `node-metrics`. Nothing is queued: each report is complete, so one that does not get through is
// followed by another, never resent once the totals have moved.

/// A run of metrics reports: its id, which the coordinator tells a restart by without the clock, its start, and the
/// last report's sequence in it.
struct MetricsReportRun {
  let id = NodeMetricsBody.newRunID()
  let startedAt: Int64
  var sequence: Int64 = 0
}

extension WorkerEngine {
  /// Reports every interval on the worker's own clock, on a task of its own, so a report waiting for an answer
  /// holds up no heartbeat and no work.
  func reportLoop() async {
    while !Task.isCancelled {
      do {
        try await environment.clock.sleep(for: .seconds(environment.limits.metricsReportIntervalSeconds))
        try await reportMetrics()
      } catch is CancellationError {
        return
      } catch {
        await pause(after: error)
      }
    }
  }

  /// Sends one report until it is answered: a new one, with the totals as they are then, after no answer or a
  /// refusal worth trying again; the same bytes after `roster_changed` while they are valid. Any other refusal
  /// ends the round, logged once for each reason until a report is taken.
  func reportMetrics() async throws {
    var backoff = Backoff()
    var request = try signedReport()
    while true {
      try Task.checkCancellation()
      switch await environment.transport.send(.reportMetrics(request.encoded)) {
      case .accepted:
        reportRefusals = []
        return
      case .refused(let problem) where problem.isRetryable:
        if problem.isRosterChanged { countResend(of: .nodeMetrics) }
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: honoredRetryAfter(problem), random: environment.random))
        if !problem.isRosterChanged || request.expiresAt <= currentTime { request = try signedReport() }
      case .refused(let problem):
        noteRefusal(problem.reason)
        return
      case .unreachable, .notSent, .heldBack, .heartbeat, .offer, .noOffer, .prekeyHeld:
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
        request = try signedReport()
      }
    }
  }

  /// Logs `reason` once until a report is taken. Past 32 reasons the rest are logged once as `other`, so a
  /// coordinator inventing reasons cannot grow what the worker remembers.
  private func noteRefusal(_ reason: String) {
    let logged =
      reportRefusals.contains(reason) || reportRefusals.count < Self.maximumReportRefusalsLogged
      ? reason : "other"
    if reportRefusals.insert(logged).inserted {
      environment.logger.warning("metrics_report_refused", metadata: ["reason": "\(logged)"])
    }
  }

  /// The most distinct refusal reasons logged until a report is taken.
  static let maximumReportRefusalsLogged = 32

  /// The next report: every series of the worker's families now, under the next sequence. It is collected at raw
  /// time, as it is signed: the coordinator holds `collected_at` to its `issued_at`, which guarded time can be past.
  ///
  /// The first run starts with the process. A raw clock that reads before the run's start, as after a reset or a
  /// forward step undone since the worker started, would put `collected_at` before `started_at`, which the
  /// coordinator refuses, so a new run starts at the time it reads.
  private func signedReport() throws -> SignedRequest {
    let collectedAt = environment.clockGuard.rawClock.now()
    let collected = wholeSeconds(collectedAt)
    let snapshot = metrics.snapshot(collectedAt: collectedAt.timeIntervalSince1970)
    var run = reportRun ?? MetricsReportRun(startedAt: Int64(snapshot.process.startedAt.rounded(.down)))
    if collected < run.startedAt { run = MetricsReportRun(startedAt: collected) }
    run.sequence += 1
    reportRun = run
    let body = try fitted(
      NodeMetricsBody(
        runID: run.id, startedAt: run.startedAt, sequence: run.sequence, collectedAt: collected,
        samples: Self.reportedSamples(of: snapshot)))
    return try requestSigner.sign(.nodeMetrics, body: body, under: heldRoster)
  }

  /// The samples of the worker's families, by their names without the namespace. Every value is a whole number:
  /// counts, bytes, thousandths of a core and seconds. One past 2^53 - 1, which the coordinator would refuse the
  /// report for, is left out.
  static func reportedSamples(of snapshot: MetricsSnapshot) -> [NodeMetricSample] {
    let names = Dictionary(uniqueKeysWithValues: MetricCatalog.reported.map { ($0.exportedName, $0.name) })
    return snapshot.families.flatMap { family -> [NodeMetricSample] in
      guard let name = names[family.name] else { return [] }
      return family.samples.compactMap { sample in
        guard let value = sample.value.flatMap({ Int64(exactly: $0) }), value <= NodeMetricSample.maximumValue
        else { return nil }
        return NodeMetricSample(name: name, labels: sample.labels, value: value)
      }
    }
  }

  /// `body` within what the coordinator takes, 512 samples and the encoded budget: the most samples, in order,
  /// that fit, found by halving; the rest are left out, and that is logged once.
  private func fitted(_ body: NodeMetricsBody) throws -> NodeMetricsBody {
    // `fitting` fits and `tooMany` does not, until they meet.
    var fitting = min(body.samples.count, NodeMetricsBody.maximumSamples)
    if try !Self.fits(body, first: fitting) {
      var tooMany = fitting
      fitting = 0
      while tooMany - fitting > 1 {
        let middle = (fitting + tooMany) / 2
        if try Self.fits(body, first: middle) { fitting = middle } else { tooMany = middle }
      }
    }
    var fitted = body
    fitted.samples = Array(body.samples.prefix(fitting))
    if fitted.samples.count < body.samples.count, !reportTrimmed {
      reportTrimmed = true
      environment.logger.warning(
        "metrics_report_trimmed",
        metadata: ["samples": "\(body.samples.count)", "sent": "\(fitted.samples.count)"])
    }
    return fitted
  }

  /// Whether `body` with its first `count` samples is within the encoded budget.
  private static func fits(_ body: NodeMetricsBody, first count: Int) throws -> Bool {
    var prefix = body
    prefix.samples = Array(body.samples.prefix(count))
    return try JSONEncoder().encode(prefix).count <= NodeMetricsBody.maximumEncodedCount
  }
}
