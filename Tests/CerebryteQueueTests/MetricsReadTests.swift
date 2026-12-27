import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteQueue

// Reading the metrics (docs/spec/metrics.md; docs/permissions.md): only with `metrics.read`, decided against the
// roster held and counted like every grant decision, and answered from memory.

private func decision(_ result: String, _ reason: String) -> [String: String] {
  ["verifier": "coordinator", "permission": "metrics.read", "result": result, "reason": reason]
}

@Test(.timeLimit(.minutes(1))) func aHolderOfMetricsReadReadsTheRegistry() async throws {
  let harness = try Harness()
  harness.queue.metrics.increment(
    MetricCatalog.directoryRequestsTotal, labels: [LabelValue(HandlingResult.accepted)])
  let snapshot = try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 1_234)
  #expect(snapshot.process.role == .coordinator)
  #expect(snapshot.process.collectedAt == 1_234)
  let names = Set(snapshot.families.map(\.name))
  #expect(names.contains(MetricCatalog.directoryRequestsTotal.exportedName))
  #expect(
    harness.queue.metrics.series(MetricCatalog.authzDecisionsTotal) == [decision("allowed", "none"): 1])
}

@Test(.timeLimit(.minutes(1))) func anIdentityWithoutMetricsReadIsRefusedAndCounted() async throws {
  let harness = try Harness()
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    _ = try await harness.queue.metricsSnapshot(for: Fleet.agent, collectedAt: 0)
  }
  // Every other permission a device may hold, unrestricted, is not this one.
  let others = Permission.catalog.filter { $0 != .metricsRead && $0.boundTo.allows(.operatorDevice) }.map {
    Grant(permission: $0.name, scope: GrantScope(), condition: .none)
  }
  try harness.changeRoster { $0.bind(Fleet.laptop, toRoleWith: others) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    _ = try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0)
  }
  #expect(
    harness.queue.metrics.series(MetricCatalog.authzDecisionsTotal) == [
      decision("denied", "permission_not_granted"): 2
    ])
}

@Test(.timeLimit(.minutes(1))) func aSuspendedOrUnknownSubjectIsRefused() async throws {
  let harness = try Harness()
  try harness.changeRoster { document in document.update(Fleet.laptop) { $0.status = .suspended } }
  await expectRejection(.permissionDenied(.subjectNotActive)) {
    _ = try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0)
  }
  await expectRejection(.permissionDenied(.unknownSubject)) {
    _ = try await harness.queue.metricsSnapshot(for: "nobody", collectedAt: 0)
  }
}

@Test(.timeLimit(.minutes(1))) func noMetricsAreReadWithoutARoster() async throws {
  let harness = try Harness(published: false)
  await expectRejection(.rosterUnavailable) {
    _ = try await harness.queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0)
  }
}

/// The database's one connection is held by another thread for the whole read: a read that ran a query would wait
/// for it, and not finish within the bound.
@Test(.timeLimit(.minutes(1))) func readingTheMetricsRunsNoQuery() async throws {
  let harness = try Harness()
  let held = Mutex(false)
  let release = DispatchSemaphore(value: 0)
  let database = harness.database
  Thread.detachNewThread {
    try? database.withConnection { _ in
      held.withLock { $0 = true }
      _ = release.wait(timeout: .now() + 20)
    }
  }
  defer { release.signal() }
  try await eventually { held.withLock { $0 } }
  let queue = harness.queue
  let read = Task { try await queue.metricsSnapshot(for: Fleet.laptop, collectedAt: 0) }
  let snapshot = try await value(of: read, within: .seconds(10))
  #expect(!snapshot.families.isEmpty)
}
