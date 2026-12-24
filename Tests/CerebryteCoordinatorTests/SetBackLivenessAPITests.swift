import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteQueue

/// What a refused heartbeat's problem body carries for a node to catch up and measure by.
private struct Refused: Decodable {
  struct Times: Decodable {
    let received_at_milliseconds: Int64
  }

  let reason: String
  let rosters: [String]?
  let roster_version: Int64?
  let clock: Times?
}

/// A heartbeat from a worker set back is answered as before, `stale_heartbeat` with the rosters and the times, and
/// counted toward its node's liveness alone (docs/spec/job-queue.md, "Node liveness").
@Test(.timeLimit(.minutes(1))) func aSetBackHeartbeatIsAnsweredAsBeforeAndCountedTowardLiveness() async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application().testInSession { client in
    let taken = try fleet.heartbeat(
      issuedAt: Fleet.start, clock: fleet.heartbeatClock(.ok, highWater: Fleet.start, at: Fleet.start))
    #expect(try await client.post("/nodes/heartbeat", taken).status == .ok)
    fleet.clock.advance(by: 15)
    let setBack = try fleet.heartbeat(
      issuedAt: Fleet.start - 15,
      clock: fleet.heartbeatClock(.behind, highWater: Fleet.start, at: Fleet.start - 15))
    let answer = try await client.post("/nodes/heartbeat", setBack)
    #expect(answer.status == .conflict)
    let refused = try answer.json(Refused.self)
    #expect(refused.reason == "stale_heartbeat")
    #expect(refused.rosters?.isEmpty == true)
    #expect(refused.roster_version == 1)
    #expect(refused.clock?.received_at_milliseconds == (Fleet.start + 15) * 1_000)
  }
  #expect(
    coordinator.queue.metrics.value(
      MetricCatalog.nodeHeartbeatsCreditedTotal, ["node": Fleet.mac, "basis": "mark"]) == 1)
}

/// Each credit is logged at info with the node, its basis, when its heartbeat was signed, the last heartbeat taken from
/// it and the mark it reported.
@Test(.timeLimit(.minutes(1))) func aCreditIsLoggedWithItsNodeAndTimes() {
  let log = CapturedLog()
  CoordinatorServer.noticeLogger(Logger(label: "test") { _ in log })(
    .heartbeatCredited(
      node: Fleet.mac, issuedAt: 1_799_999_800, lastTaken: 1_800_000_000, highWater: 1_800_000_005))
  #expect(log.all.map(\.1) == ["node_heartbeat_credited"])
  #expect(log.all.first?.0 == .info)
  #expect(
    log.all.first?.2 == [
      "node_id": "\(Fleet.mac)", "basis": "mark", "issued_at": "1799999800",
      "last_heartbeat_issued_at": "1800000000", "high_water": "1800000005",
    ])
}

/// A credit that could not be recorded is logged as a warning with its node and the queue's reason.
@Test(.timeLimit(.minutes(1))) func aFailedCreditIsLoggedWithItsNodeAndReason() {
  let log = CapturedLog()
  CoordinatorServer.noticeLogger(Logger(label: "test") { _ in log })(
    .heartbeatCreditFailed(node: Fleet.mac, reason: "store_unavailable"))
  #expect(log.all.map(\.1) == ["heartbeat_credit_failed"])
  #expect(log.all.first?.0 == .warning)
  #expect(log.all.first?.2 == ["node_id": "\(Fleet.mac)", "reason": "store_unavailable"])
}
