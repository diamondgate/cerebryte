import CerebryteAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteCoordinator

// The JSON the metrics read answers is the library's snapshot in the spec's schema (docs/spec/metrics.md, "Formats").

private func sampleSnapshot() -> MetricsSnapshot {
  let registry = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000.5)
  registry.increment(MetricCatalogue.handshakesTotal, by: 3, labels: [LabelValue(HandshakeResult.opened)])
  registry.observe(MetricCatalogue.handshakeSeconds, seconds: 0.25)
  registry.set(MetricCatalogue.rosterDeliveryBytes, to: 4096)
  if let node = MetricNodeID("mac-1") {
    registry.set(MetricCatalogue.nodeHeartbeatAgeSeconds, to: 7, labels: [LabelValue(node: node)])
  }
  return registry.snapshot(collectedAt: 1_700_000_100)
}

@Test(.timeLimit(.minutes(1))) func theSchemasSnapshotReadsBackAsTheLibrarysSnapshot() throws {
  let snapshot = sampleSnapshot()
  let served = try JSONEncoder().encode(try Components.Schemas.MetricsSnapshot(snapshot))
  #expect(try JSONDecoder().decode(MetricsSnapshot.self, from: served) == snapshot)
}

@Test(.timeLimit(.minutes(1))) func theLibrarysJSONDecodesAsTheSchemasSnapshot() throws {
  let snapshot = sampleSnapshot()
  let encoded = try JSONMetricsEncoder.encode(snapshot)
  let decoded = try JSONDecoder().decode(Components.Schemas.MetricsSnapshot.self, from: encoded)
  #expect(decoded == (try Components.Schemas.MetricsSnapshot(snapshot)))
  let units = decoded.families.compactMap(\.unit?.rawValue)
  #expect(Set(units) == ["seconds", "bytes"])
}

/// A peer the roster has since suspended reads nothing, though its session were still held.
@Test(.timeLimit(.minutes(1))) func aSuspendedPeerIsRefusedTheMetrics() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let suspended = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].status = .suspended
    }
  }
  coordinator.roster.replace(with: RosterHolder.Trust(roster: suspended, highestEpochSeen: 1))
  let api = CoordinatorAPI(queue: coordinator.queue)
  let json = try await RequestPrincipal.$current.withValue(Fleet.laptop) { try await api.getMetrics(.init()) }
  let text = try await RequestPrincipal.$current.withValue(Fleet.laptop) {
    try await api.getMetricsText(.init())
  }
  guard case .default(let status, let problem) = json else {
    Issue.record("a suspended peer read the metrics")
    return
  }
  #expect(status == 403)
  #expect(try problem.body.json.reason == "subject_not_active")
  guard case .default(let textStatus, _) = text else {
    Issue.record("a suspended peer read the metrics as text")
    return
  }
  #expect(textStatus == 403)
}
