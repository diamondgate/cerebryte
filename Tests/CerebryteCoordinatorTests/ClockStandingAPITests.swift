import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteQueue

// Each heartbeat's reading moves its node's clock standing against the offset limits, and while the standing withholds
// work the node is offered none (docs/spec/time.md, "Limits"). These go through real heartbeats under the fleet's
// manual clock; the nodes here skew their clocks on purpose.

/// The parts of a heartbeat's answer these tests read.
private struct Answer: Decodable {
  struct Times: Decodable {
    let replied_at_milliseconds: Int64
  }

  struct Standing: Decodable, Equatable {
    let standing: String
    let offset_milliseconds: Int64?
    let bound_milliseconds: Int64?
    let warn_milliseconds: Int64
    let refuse_milliseconds: Int64
  }

  struct Reply: Decodable {
    let status: String
  }

  let attempts: [Reply]
  let clock: Times?
  let clock_standing: Standing?
}

/// A refusal for the node's clock.
private struct OffsetProblem: Decodable {
  let reason: String
  let detail: String?
  let clock_offset_milliseconds: Int64?
  let clock_offset_bound_milliseconds: Int64?
}

/// A node whose clock reads `ahead` milliseconds past the coordinator's, heartbeating 15 s apart and echoing each
/// answer, which comes 10 ms after the coordinator replied by the coordinator's clock.
private actor SkewedNode {
  let fleet: Fleet
  let node: String
  private var ahead: Int64
  private var echo: HeartbeatExchange?

  init(_ fleet: Fleet, _ node: String = Fleet.mac, ahead: Int64 = 0) {
    self.fleet = fleet
    self.node = node
    self.ahead = ahead
  }

  func skew(_ ahead: Int64) { self.ahead = ahead }

  /// One heartbeat, listing `running`, then 15 s on the fleet's clock.
  func beat(_ client: some TestClientProtocol, running: [AttemptReference] = []) async throws -> Answer {
    let sentAt = wholeMilliseconds(fleet.clock.now()) + ahead
    let issued = wholeSeconds(milliseconds: sentAt)
    let clock = HeartbeatClock(
      state: .ok, highWater: issued, sentAtMilliseconds: sentAt, lastExchange: echo)
    let response = try await client.post(
      "/nodes/heartbeat", try fleet.heartbeat(by: node, running: running, issuedAt: issued, clock: clock))
    #expect(response.status == .ok)
    let answer = try response.json(Answer.self)
    if let times = answer.clock {
      echo = HeartbeatExchange(
        sentAtMilliseconds: sentAt, receivedAtMilliseconds: times.replied_at_milliseconds + ahead + 10)
    }
    fleet.clock.advance(by: 15)
    return answer
  }

  /// Heartbeats until its standing is `standing`, at most `limit`; the standing each answer carried.
  func beat(
    _ client: some TestClientProtocol, until standing: String, limit: Int = 8
  ) async throws -> [String] {
    var seen: [String] = []
    while seen.last != standing, seen.count < limit {
      seen.append(try await beat(client).clock_standing?.standing ?? "none")
    }
    return seen
  }
}

/// A node that measures is offered nothing after the coordinator starts until a reading of it is within the refuse
/// limit, which the first complete exchange gives: the heartbeat that echoes the first answer opens it.
@Test(.timeLimit(.minutes(1))) func aMeasuringNodeIsOfferedWorkFromItsFirstReadingWithinTheRefuseLimit()
  async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let node = SkewedNode(fleet, ahead: 300)
  try await coordinator.application().test(.router) { client in
    #expect(try await client.post("/jobs", try fleet.jobSpec()).status == .created)
    let first = try await node.beat(client)
    #expect(first.clock_standing?.standing == "unmeasured")
    #expect(first.clock_standing?.warn_milliseconds == 1_000)
    #expect(first.clock_standing?.refuse_milliseconds == 5_000)
    #expect(try await client.post("/attempts/claim", try fleet.claim()).status == .noContent)
    let second = try await node.beat(client)
    let standing = try #require(second.clock_standing)
    #expect(standing.standing == "ok")
    #expect(standing.offset_milliseconds.map { abs($0 - 300) <= 15 } == true)
    #expect(standing.bound_milliseconds.map { $0 <= 15 } == true)
    #expect(try await client.post("/attempts/claim", try fleet.claim()).status == .ok)
  }
}

/// A node 6 s ahead turns `refused` after three readings beyond the refuse limit. Its held offer ends `clock_offset`,
/// requeued with no retry counted, its waiting claim ends with no work, and its next claim is refused 403 with the
/// reading; what it runs goes on and its heartbeats are taken. Once its clock is set right, three readings back inside
/// end the refusal, and it is offered work again.
@Test(.timeLimit(.minutes(1))) func aNodeBeyondTheRefuseLimitIsWithheldWorkUntilItsClockIsSetRight()
  async throws
{
  let log = CapturedLog()
  let alerts = Mutex<[QueueAlert]>([])
  let coordinator = try Coordinator(alerts: { alert in alerts.withLock { $0.append(alert) } })
  let fleet = coordinator.fleet
  let node = SkewedNode(fleet)
  try await coordinator.application(log: log).test(.router) { client in
    #expect(try await node.beat(client, until: "ok") == ["unmeasured", "ok"])
    let running = try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self)
    let offered = try await client.post("/attempts/claim", try fleet.claim()).json(AssignmentBody.self)
    #expect(offered.job_id == running.job_id)
    let started = try await client.post(
      "/jobs/\(running.job_id)/attempts/1/start", try fleet.start(running.job_id, attempt: 1))
    #expect(started.status == .ok)
    let held = try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self)
    #expect(try await client.post("/attempts/claim", try fleet.claim()).status == .ok)
    let waiting = Task { try await client.post("/attempts/claim", try fleet.claim(waitSeconds: 25)) }
    try await eventually { await coordinator.queue.waitingClaims == 1 }

    await node.skew(6_000)
    // The first heartbeat 6 s ahead echoes an exchange from before, but its own time shows it past the estimate's
    // bound, which it is judged by; each after it reads 6 s ahead.
    #expect(try await node.beat(client, until: "refused") == ["ok", "ok", "refused"])
    #expect(try await waiting.value.status == .noContent)
    let requeued = try await coordinator.queue.job(held.job_id, for: Fleet.laptop)
    #expect(requeued.state == .queued)
    #expect(requeued.stateReason == .clockOffset)
    #expect(requeued.infrastructureRetries == 0)
    #expect(requeued.attempts.first?.state == .abandoned)
    let refused = try await client.post("/attempts/claim", try fleet.claim())
    #expect(refused.status == .forbidden)
    let problem = try refused.json(OffsetProblem.self)
    #expect(problem.reason == "clock_offset_exceeded")
    #expect(problem.clock_offset_milliseconds.map { abs($0 - 6_000) <= 15 } == true)
    #expect(problem.clock_offset_bound_milliseconds.map { $0 <= 15 } == true)
    #expect(problem.detail?.contains("5000 ms") == true)
    let still = try await node.beat(client, running: [AttemptReference(jobID: running.job_id, attempt: 1)])
    #expect(still.attempts.map(\.status) == ["started"])
    #expect(still.clock_standing?.standing == "refused")
    #expect(try await coordinator.queue.job(running.job_id, for: Fleet.laptop).state == .running)

    await node.skew(0)
    #expect(
      try await node.beat(client, until: "ok") == ["refused", "refused", "refused", "ok"])
    #expect(try await client.post("/attempts/claim", try fleet.claim()).status == .ok)
  }
  let raised = alerts.withLock { $0 }
  #expect(raised.filter { if case .clockOffsetRefused(Fleet.mac, _) = $0 { true } else { false } }.count == 1)
  #expect(
    coordinator.queue.metrics.value(MetricCatalogue.nodeClockOffsetWithheldTotal, ["node": Fleet.mac]) == 3)
  #expect(
    coordinator.queue.metrics.value(
      MetricCatalogue.nodeClockStanding, ["node": Fleet.mac, "standing": "ok"]) == 1)
}

/// A vault node is refused at the vault's 2 s, where another node is only warned. The first heartbeat of each, its
/// answer not yet echoed, counts already: it was received after it was sent, so it shows the node at least that far
/// ahead.
@Test(.timeLimit(.minutes(1))) func aVaultNodeIsRefusedAtTheVaultLimit() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let vault = SkewedNode(fleet, Fleet.vault, ahead: 2_500)
  let mac = SkewedNode(fleet, ahead: 2_500)
  try await coordinator.application().test(.router) { client in
    var vaultSeen: [String] = []
    var macSeen: [String] = []
    for _ in 1...4 {
      vaultSeen.append(try await vault.beat(client).clock_standing?.standing ?? "none")
      macSeen.append(try await mac.beat(client).clock_standing?.standing ?? "none")
    }
    #expect(vaultSeen == ["unmeasured", "unmeasured", "refused", "refused"])
    #expect(macSeen == ["unmeasured", "ok", "warning", "warning"])
    let standing = try #require(try await vault.beat(client).clock_standing)
    #expect(standing.warn_milliseconds == 1_000)
    #expect(standing.refuse_milliseconds == 2_000)
  }
}

/// A heartbeat without `clock`, or whose `clock` does not say when it was signed, is refused 400 `malformed_body`,
/// and its node is not heard, so its claim is refused `heartbeat_required`: no reading of its clock is made from its
/// header's second.
@Test(.timeLimit(.minutes(1))) func aHeartbeatWithoutItsOwnTimeIsRefusedAndJudgesNothing() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let members =
    #""capacity":{"memory_bytes":17179869184,"cpu_millis":8000,"gpus":1,"macos_vm_slots":2},"running":[]"#
  try await coordinator.application().test(.router) { client in
    for body in ["{\(members)}", #"{\#(members),"clock":{"state":"ok","high_water":1800000000}}"#] {
      let heartbeat = try fleet.sign(.heartbeat, body: Data(body.utf8), by: Fleet.mac)
      let answer = try await client.post("/nodes/heartbeat", heartbeat)
      #expect(answer.status == .badRequest)
      #expect(answer.problem?.reason == "malformed_body")
      let claimed = try await client.post("/attempts/claim", try fleet.claim())
      #expect(claimed.status == .conflict)
      #expect(claimed.problem?.reason == "heartbeat_required")
    }
  }
  #expect(coordinator.queue.clockOffsets.standing(of: Fleet.mac) == nil)
  #expect(
    coordinator.queue.metrics.value(MetricCatalogue.nodeClockStanding, ["node": Fleet.mac, "standing": "ok"])
      == nil)
}
