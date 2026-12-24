import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Foundation

// What the queue counts and gauges (docs/spec/metrics.md, docs/operations.md "Observability"). Counters are
// recorded where the change is made, and those that ride a database transaction only once it commits. Gauges
// that come from the database are read by the sweep, so a read of the metrics runs no SQL.

extension JobStateLabel {
  init(_ state: JobState) {
    switch state {
    case .queued: self = .queued
    case .assigned: self = .assigned
    case .running: self = .running
    case .cancelRequested: self = .cancelRequested
    case .succeeded: self = .succeeded
    case .failed: self = .failed
    case .canceled: self = .canceled
    case .expired: self = .expired
    case .outcomeUnknown: self = .outcomeUnknown
    }
  }
}

extension TransitionReasonLabel {
  init(_ reason: TransitionReason) { self = TransitionReasonLabel(rawValue: reason.rawValue) ?? .other }
}

extension ObjectTypeLabel {
  /// `none` for a request that is not a signed object, `other` for a type the label does not name.
  init(_ type: ObjectType?) {
    guard let type else {
      self = .none
      return
    }
    self = ObjectTypeLabel(rawValue: type.name) ?? .other
  }
}

extension RosterSourceLabel {
  init(_ source: RosterSource) {
    switch source {
    case .load: self = .load
    case .publish: self = .publish
    }
  }
}

extension SealingCheckLabel {
  init(_ check: SealingCheck) {
    switch check {
    case .dropPrekeys: self = .dropPrekeys
    case .nodesWithoutPrekey: self = .nodesWithoutPrekey
    case .jobsWithoutRecipient: self = .jobsWithoutRecipient
    }
  }
}

extension LivenessLabel {
  init(_ liveness: Liveness) {
    switch liveness {
    case .alive: self = .alive
    case .suspect: self = .suspect
    case .lost: self = .lost
    }
  }
}

extension AuthorizationDecision {
  /// The labels of `authz_decisions_total` for this decision of the coordinator about `permission`.
  func labels(for permission: Permission) -> [LabelValue]? {
    guard let permission = PermissionLabel(rawValue: permission.name) else { return nil }
    let verifier = LabelValue(VerifierLabel.coordinator)
    switch self {
    case .allowed:
      return [verifier, LabelValue(permission), LabelValue(DecisionResult.allowed), LabelValue(Reason.none)]
    case .denied(let denial):
      return [
        verifier, LabelValue(permission), LabelValue(DecisionResult.denied),
        LabelValue(Reason(token: denial.rawValue)),
      ]
    }
  }
}

/// How an offer that counts toward exclusion ended: each kind has its own threshold.
enum ExclusionEnd {
  case abandoned, clockRefused
}

/// What excludes a node from a job: a refusal of it, or its offers lapsing, or refused for its clock, too often.
struct ExclusionBasis {
  var refused: Bool
  var abandoned: Int64
  var clockRefused: Int64

  func excludes(_ thresholds: (abandoned: Int64, clock: Int64)) -> Bool {
    refused || abandoned >= thresholds.abandoned || clockRefused >= thresholds.clock
  }
}

/// A change the queue makes in a transaction, counted once the transaction commits.
enum Counted {
  case transition(to: JobState, reason: TransitionReason)
  /// An offer ended unstarted: timed out, or its node went suspect.
  case lapsedOffer(node: String)
  case overCapacity(node: String)
  /// The node refused an offer because its clock refuses new work.
  case clockRefused(node: String)
  /// An offer ended for the node's clock standing.
  case clockOffsetWithheld(node: String)
  /// The node may have become excluded from a job: an offer of it ended abandoned, for its clock or otherwise, or a
  /// refusal of it was recorded. Whether it did is read once the transaction has committed, as a failed read inside
  /// it could roll it back.
  case exclusionCandidate(job: Data, node: String, end: ExclusionEnd?, newRefusal: Bool)
  /// A node's act the coordinator logs on the node, such as running an attempt it was never told to start.
  case violation(node: String, reason: TransitionReason)
  /// A grant decision made inside the transaction.
  case decision(labels: [LabelValue], denied: Bool)
}

extension JobQueue {
  /// Counts what the transaction that just committed changed.
  func countCommitted() {
    let counted = uncommitted
    uncommitted.removeAll()
    countExclusions(among: counted)
    for item in counted {
      switch item {
      case .transition(let state, let reason):
        metrics.increment(
          MetricCatalog.queueTransitionsTotal,
          labels: [LabelValue(JobStateLabel(state)), LabelValue(TransitionReasonLabel(reason))])
      case .lapsedOffer(let node): increment(MetricCatalog.nodeOffersLapsedTotal, node: node)
      case .overCapacity(let node): increment(MetricCatalog.nodeOverCapacityTotal, node: node)
      case .clockRefused(let node): increment(MetricCatalog.nodeClockRefusalsTotal, node: node)
      case .clockOffsetWithheld(let node): countWithheld(from: node)
      case .exclusionCandidate: break
      case .decision(let labels, _): metrics.increment(MetricCatalog.authzDecisionsTotal, labels: labels)
      case .violation(let node, let reason):
        increment(
          MetricCatalog.nodeProtocolViolationsTotal, node: node,
          then: [LabelValue(Reason(token: reason.rawValue))])
      }
    }
  }

  /// Counts the denials among what a transaction that did not commit decided, and forgets the rest.
  func countDenials() {
    for case .decision(let labels, true) in uncommitted {
      metrics.increment(MetricCatalog.authzDecisionsTotal, labels: labels)
    }
    uncommitted.removeAll()
  }

  /// Counts the node events an attempt's end is: an offer lapsed or refused for capacity, and notes the end of an
  /// offer as a candidate for the exclusion it may cause. It reads nothing, so it cannot fail the transaction.
  func countEnd(of attempt: AttemptRow, as state: AttemptState, reason: TransitionReason) {
    switch reason {
    case .offerTimedOut, .nodeSuspect: uncommitted.append(.lapsedOffer(node: attempt.nodeID))
    case .overCapacity: uncommitted.append(.overCapacity(node: attempt.nodeID))
    case .clockRefused: uncommitted.append(.clockRefused(node: attempt.nodeID))
    case .clockOffset: uncommitted.append(.clockOffsetWithheld(node: attempt.nodeID))
    default: break
    }
    guard state == .abandoned, reason != .startNotPermitted, reason != .clockOffset else { return }
    uncommitted.append(
      .exclusionCandidate(
        job: attempt.jobID, node: attempt.nodeID, end: reason == .clockRefused ? .clockRefused : .abandoned,
        newRefusal: false))
  }

  /// Records that `node` refused the job, which excludes it from it, and notes a refusal that is not a repeat as a
  /// candidate for the exclusion it may cause.
  func refuse(_ job: Data, by node: String, at now: Int64, in connection: Connection) throws {
    try connection.recordRefusal(job: job, node: node, at: now)
    guard connection.changes > 0 else { return }
    uncommitted.append(.exclusionCandidate(job: job, node: node, end: nil, newRefusal: true))
  }

  /// After the commit, counts each node and job whose exclusion the transaction began: those a refusal excluded, and
  /// those whose abandoned offers, or offers refused for the node's clock, reached their threshold in it, once each,
  /// and raises `clock_refusals_repeated` for the latter. When the store cannot say, nothing is counted; the request
  /// has been answered by then.
  private func countExclusions(among counted: [Counted]) {
    struct Pair: Hashable {
      let job: Data
      let node: String
    }
    var ends: [Pair: ExclusionBasis] = [:]
    var refused: Set<Pair> = []
    var order: [Pair] = []
    for case .exclusionCandidate(let job, let node, let end, let newRefusal) in counted {
      let pair = Pair(job: job, node: node)
      if ends[pair] == nil, !refused.contains(pair) { order.append(pair) }
      var basis = ends[pair] ?? ExclusionBasis(refused: false, abandoned: 0, clockRefused: 0)
      switch end {
      case .abandoned: basis.abandoned += 1
      case .clockRefused: basis.clockRefused += 1
      case nil: break
      }
      ends[pair] = basis
      if newRefusal { refused.insert(pair) }
    }
    let thresholds = (
      abandoned: policy.abandonedOffersBeforeExclusion, clock: clockRefusalsExclusionThreshold
    )
    for pair in order {
      guard let now = try? read({ try $0.exclusionBasis(job: pair.job, node: pair.node) }) else { continue }
      let these = ends[pair] ?? ExclusionBasis(refused: false, abandoned: 0, clockRefused: 0)
      let before = ExclusionBasis(
        refused: now.refused && !refused.contains(pair), abandoned: now.abandoned - these.abandoned,
        clockRefused: now.clockRefused - these.clockRefused)
      guard now.excludes(thresholds), !before.excludes(thresholds) else { continue }
      increment(MetricCatalog.nodeExclusionsTotal, node: pair.node)
      if now.clockRefused >= thresholds.clock {
        alerts(
          .clockRefusalsRepeated(node: pair.node, jobID: pair.job.lowercaseHex, refusals: now.clockRefused))
      }
    }
  }

  /// Counts a claim, start or offer withheld from `node` for its clock standing.
  nonisolated func countWithheld(from node: String) {
    increment(MetricCatalog.nodeClockOffsetWithheldTotal, node: node)
  }

  /// Counts a heartbeat from `node` refused but counted toward its liveness, on `basis`.
  nonisolated func countCredited(from node: String, on basis: HeartbeatCreditBasis) {
    increment(MetricCatalog.nodeHeartbeatsCreditedTotal, node: node, then: [LabelValue(basis)])
  }

  /// Counts a heartbeat from `node` that would have counted toward its liveness, but could not be recorded.
  nonisolated func countCreditFailed(from node: String) {
    increment(MetricCatalog.nodeHeartbeatCreditFailuresTotal, node: node)
  }

  private nonisolated func increment(
    _ family: MetricFamily, node: String, then labels: [LabelValue] = []
  ) {
    guard let node = MetricNodeID(node) else { return }
    metrics.increment(family, labels: [LabelValue(node: node)] + labels)
  }

  // MARK: Gauges

  /// Reads what the database says into the gauges, and drops the series of nodes the roster no longer lists. Run
  /// with every sweep.
  /// A sweep never fails for it: when the database cannot be read the gauges keep their last values, and the
  /// failure is noticed.
  func refreshMetrics(at now: Int64) {
    let reading: Reading
    do {
      reading = try read { connection in
        Reading(
          jobs: try connection.openJobCounts(), oldestQueued: try connection.oldestQueuedJobs(),
          nodes: try connection.nodes(), pendingEnrollment: try connection.pendingEnrollmentCount(at: now))
      }
    } catch {
      notices(.metricsRefreshFailed(reason: error.reason))
      return
    }
    // Last, once the nodes the roster no longer lists are forgotten; with no roster, of every node heard.
    defer { checkClockAlerts(alive: Self.alive(reading.nodes)) }
    for state in OpenJobState.allCases {
      metrics.set(
        MetricCatalog.queueJobs, to: Double(reading.jobs[state.rawValue] ?? 0), labels: [LabelValue(state)])
    }
    for band in BandLabel.allCases {
      let since = reading.oldestQueued[band.rawValue]
      metrics.set(
        MetricCatalog.queueOldestWaitSeconds, to: since.map { Double(max(0, now - $0)) } ?? 0,
        labels: [LabelValue(band)])
    }
    metrics.set(MetricCatalog.queueJobsWithoutRecipient, to: Double(jobsWithoutRecipient.count))
    metrics.set(MetricCatalog.enrollmentPending, to: Double(reading.pendingEnrollment))
    guard let roster = gate.roster.current?.roster else { return }
    refreshRosterMetrics(of: roster, at: now)
    refreshNodeMetrics(reading.nodes, under: roster, at: now)
  }

  private struct Reading: Sendable {
    let jobs: [String: Int64]
    let oldestQueued: [String: Int64]
    let nodes: [NodeRow]
    let pendingEnrollment: Int64
  }

  private func refreshRosterMetrics(of roster: VerifiedRoster, at now: Int64) {
    let verifier = [LabelValue(VerifierLabel.coordinator)]
    metrics.set(MetricCatalog.authzRosterVersion, to: Double(roster.rosterVersion), labels: verifier)
    if let age = RosterStaleness(roster: roster, checkpoint: checkpoint).age(at: now) {
      metrics.set(MetricCatalog.authzRosterAgeSeconds, to: Double(age), labels: verifier)
    } else {
      metrics.clear(MetricCatalog.authzRosterAgeSeconds)
    }
  }

  private func refreshNodeMetrics(_ rows: [NodeRow], under roster: VerifiedRoster, at now: Int64) {
    let listed = Set(roster.document.identities.filter { $0.kind == .node }.map(\.id))
    metrics.retainNodes(Set(listed.compactMap(MetricNodeID.init)))
    clockOffsets.retain(listed)
    let active = Set(listed.filter { Self.isActive($0, in: roster, at: now) })
    let reports = nodeMetrics.withLock { reports in
      reports.retain(active)
      return reports.reports.values.map { (node: $0.nodeID, receivedElapsed: $0.receivedElapsed) }
    }
    // Cleared first, so a report dropped since the last sweep leaves no age behind. Ages are measured on the
    // monotonic clock, so they grow while guarded time stands at the mark.
    metrics.clear(MetricCatalog.nodeMetricsReportAgeSeconds)
    let elapsed = elapsedSeconds
    for report in reports {
      guard let id = MetricNodeID(report.node) else { continue }
      metrics.set(
        MetricCatalog.nodeMetricsReportAgeSeconds, to: Double(max(0, elapsed - report.receivedElapsed)),
        labels: [LabelValue(node: id)])
    }
    var counts: [Liveness: Int] = [:]
    for node in rows where listed.contains(node.nodeID) {
      counts[node.liveness, default: 0] += 1
      guard let id = MetricNodeID(node.nodeID) else { continue }
      let label = [LabelValue(node: id)]
      metrics.set(
        MetricCatalog.nodeHeartbeatAgeSeconds, to: Double(max(0, now - node.lastHeartbeatReceivedAt)),
        labels: label)
      metrics.set(
        MetricCatalog.nodeCapacityMemoryBytes, to: Double(node.capacity.memoryBytes), labels: label)
      metrics.set(MetricCatalog.nodeCapacityCpuMillis, to: Double(node.capacity.cpuMillis), labels: label)
    }
    for liveness in [Liveness.alive, .suspect, .lost] {
      metrics.set(
        MetricCatalog.nodes, to: Double(counts[liveness] ?? 0),
        labels: [LabelValue(LivenessLabel(liveness))])
    }
  }
}

extension Connection {
  /// Jobs not yet finished, by state.
  func openJobCounts() throws -> [String: Int64] {
    Dictionary(
      uniqueKeysWithValues: try rows(
        """
        SELECT state, count(*) FROM jobs
        WHERE state IN ('queued', 'assigned', 'running', 'cancel_requested', 'outcome_unknown')
        GROUP BY state
        """
      ) { (try $0.text(0), try $0.integer(1)) })
  }

  /// For each band with a queued job, when its oldest began to wait: its submission, or the end of its retry
  /// back-off if that came later.
  func oldestQueuedJobs() throws -> [String: Int64] {
    Dictionary(
      uniqueKeysWithValues: try rows(
        """
        SELECT band, min(max(submitted_at, not_before)) FROM jobs WHERE state = 'queued' GROUP BY band
        """
      ) { (try $0.text(0), try $0.integer(1)) })
  }

  /// Requests held with no response whose slot has not expired.
  func pendingEnrollmentCount(at now: Int64) throws -> Int64 {
    try row(
      "SELECT count(*) FROM enrollment_requests WHERE response IS NULL AND expires_at >= ?1", [.integer(now)]
    ) { try $0.integer(0) } ?? 0
  }

  /// What excludes `node` from the job: whether it refused it, how many of its offers lapsed, and how many it refused
  /// for its clock.
  func exclusionBasis(job: Data, node: String) throws -> ExclusionBasis {
    try row(
      """
      SELECT EXISTS (SELECT 1 FROM job_refusals WHERE job_id = ?1 AND node_id = ?2),
        (SELECT count(*) FROM attempts
          WHERE job_id = ?1 AND node_id = ?2 AND state = 'abandoned'
            AND end_reason NOT IN ('start_not_permitted', 'clock_refused', 'clock_offset')),
        (SELECT count(*) FROM attempts
          WHERE job_id = ?1 AND node_id = ?2 AND state = 'abandoned' AND end_reason = 'clock_refused')
      """, [.blob(job), .text(node)]
    ) {
      ExclusionBasis(
        refused: try $0.integer(0) != 0, abandoned: try $0.integer(1), clockRefused: try $0.integer(2))
    } ?? ExclusionBasis(refused: false, abandoned: 0, clockRefused: 0)
  }
}
