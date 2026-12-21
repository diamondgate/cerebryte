import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol

// What the worker counts and gauges (docs/operations.md, "Worker metrics"): each family of the catalogue's worker
// section, recorded at the event it names. The registry is the worker's own; its scrape listener serves it, every
// series labeled with the node's id.

extension ObjectTypeLabel {
  /// `other` for a type the label does not name.
  init(_ type: ObjectType) { self = ObjectTypeLabel(rawValue: type.name) ?? .other }
}

extension MemoryLevel {
  init(_ level: MemoryPressureLevel) {
    switch level {
    case .warning: self = .warning
    case .critical: self = .critical
    }
  }
}

extension WorkerEngine {
  /// What the worker serves: its registry as of `collectedAt`, every series labeled with the node's id.
  nonisolated func labeledSnapshot(collectedAt: Double) -> MetricsSnapshot {
    let snapshot = metrics.snapshot(collectedAt: collectedAt)
    guard let node = MetricNodeID(environment.identity.nodeID) else { return snapshot }
    return snapshot.labeled(node: node)
  }

  /// The capacity the worker reports, gauged once: it is detected at start and does not change.
  nonisolated func gaugeCapacity() {
    metrics.set(MetricCatalogue.workerCapacityMemoryBytes, to: Double(environment.capacity.memoryBytes))
    metrics.set(MetricCatalogue.workerCapacityCpuMillis, to: Double(environment.capacity.cpuMillis))
    metrics.set(MetricCatalogue.workerAttemptsRunning, to: 0)
  }

  func countOffer(_ outcome: AdmissionOutcome) {
    switch outcome {
    case .admitted:
      metrics.increment(
        MetricCatalogue.workerOffersTotal,
        labels: [LabelValue(OfferResult.admitted), LabelValue(Reason.none)])
    case .refused(let reason):
      metrics.increment(
        MetricCatalogue.workerOffersTotal,
        labels: [LabelValue(OfferResult.refused), LabelValue(Reason(token: reason))])
    case .duplicate, .lapsed:
      // A duplicate was counted when first offered; a lapsed offer was neither admitted nor refused.
      break
    }
  }

  func countVerificationFailure(of objectType: ObjectType, reason: String) {
    metrics.increment(
      MetricCatalogue.workerVerificationFailuresTotal,
      labels: [LabelValue(ObjectTypeLabel(objectType)), LabelValue(Reason(token: reason))])
  }

  func countRecovery(_ kind: RecoveryKind) {
    metrics.increment(MetricCatalogue.workerRestartRecoveriesTotal, labels: [LabelValue(kind)])
  }

  /// A result sent again, by why the last send did not settle: a reason the coordinator gave, or `unreachable`.
  func countResultRetry(_ reason: Reason) {
    metrics.increment(MetricCatalogue.workerOutboxRetriesTotal, labels: [LabelValue(reason)])
  }

  func countMemoryPressure(_ level: MemoryPressureLevel) {
    metrics.increment(
      MetricCatalogue.workerMemoryPressureEventsTotal, labels: [LabelValue(MemoryLevel(level))])
  }

  func gaugeRunningAttempts() {
    metrics.set(MetricCatalogue.workerAttemptsRunning, to: Double(executions.count))
  }

  func gaugeOutbox() {
    do {
      let waiting = try environment.database.withConnection { try $0.pendingResults() }.count
      metrics.set(MetricCatalogue.workerOutboxResults, to: Double(waiting))
    } catch {
      environment.logger.error("outbox_not_gauged", metadata: ["error": "\(error)"])
    }
  }
}
