import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import CerebryteCoordinator

// A heartbeat's answer says when the coordinator received it and replied, by its raw clock, and a heartbeat that
// echoes the times of its node's last answer gives the coordinator its measure of the node's clock
// (docs/spec/time.md, "Measurement").

/// The times of an exchange, as a heartbeat's answer or refusal carries them.
private struct Answered: Decodable {
  struct Times: Decodable, Equatable {
    let received_at_milliseconds: Int64
    let replied_at_milliseconds: Int64
  }

  let reason: String?
  let clock: Times?
}

/// A heartbeat by the Mac whose clock reads `ahead` milliseconds past the coordinator's, echoing `echo`; or, at
/// `issuedAt`, signed at the start of that second.
private func heartbeat(
  _ fleet: Fleet, ahead: Int64, echo: HeartbeatExchange? = nil, issuedAt: Int64? = nil
) throws -> (object: Data, sentAt: Int64) {
  let sentAt = issuedAt.map { $0 * 1_000 } ?? wholeMilliseconds(fleet.clock.now()) + ahead
  let issued = wholeSeconds(milliseconds: sentAt)
  let clock = HeartbeatClock(state: .ok, highWater: issued, sentAtMilliseconds: sentAt, lastExchange: echo)
  return (try fleet.heartbeat(issuedAt: issued, clock: clock), sentAt)
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatsAnswerSaysWhenTheCoordinatorReceivedItAndReplied() async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  fleet.clock.advance(by: 0.25)
  try await coordinator.application().test(.router) { client in
    let answer = try await client.post("/nodes/heartbeat", try heartbeat(fleet, ahead: 0).object)
    #expect(answer.status == .ok)
    let times = try #require(try answer.json(Answered.self).clock)
    #expect(times.received_at_milliseconds == Fleet.start * 1_000 + 250)
    #expect(times.replied_at_milliseconds >= times.received_at_milliseconds)
  }
}

/// The node's next heartbeat echoes when it signed the last and when the answer came: with the coordinator's own
/// times of that answer, the coordinator has the node's clock within the exchange's bounds, and exports it.
@Test(.timeLimit(.minutes(1))) func theCoordinatorMeasuresANodeFromTheEchoOfItsLastAnswer() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let metrics = coordinator.queue.metrics
  try await coordinator.application().test(.router) { client in
    let first = try heartbeat(fleet, ahead: 2_000)
    let answer = try #require(
      try await client.post("/nodes/heartbeat", first.object).json(Answered.self).clock)
    fleet.clock.advance(by: 15)
    let echo = HeartbeatExchange(
      sentAtMilliseconds: first.sentAt, receivedAtMilliseconds: answer.replied_at_milliseconds + 2_010)
    let second = try await client.post(
      "/nodes/heartbeat", try heartbeat(fleet, ahead: 2_000, echo: echo).object)
    #expect(second.status == .ok)
    let estimate = try #require(coordinator.queue.clockOffsets.estimate(of: Fleet.mac))
    #expect(estimate.sample.lowest == first.sentAt - answer.received_at_milliseconds - 1)
    #expect(estimate.sample.highest == 2_011)
    #expect(estimate.sample.lowest < 2_000)
    #expect(
      metrics.value(MetricCatalogue.nodeClockSamplesTotal, ["node": Fleet.mac, "result": "taken"]) == 1)
    #expect(metrics.value(MetricCatalogue.nodeClockOffsetSeconds, ["node": Fleet.mac]) != nil)
  }
}

/// Each sample is made at the coordinator's monotonic clock when it received the heartbeat: a node drifting 12 ms in
/// the 15 s between two is within the floor, 5 ms, and the drift since, 500 ppm of 15 s, so its estimate goes on.
@Test(.timeLimit(.minutes(1))) func aNodeDriftingBetweenHeartbeatsIsTheSameOffset() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let metrics = coordinator.queue.metrics
  try await coordinator.application().test(.router) { client in
    let first = try heartbeat(fleet, ahead: 2_000)
    let answered = try #require(
      try await client.post("/nodes/heartbeat", first.object).json(Answered.self).clock)
    fleet.clock.advance(by: 15)
    // Bounds 1 999 and 2 011, then 2 023 and 2 035.
    let second = try heartbeat(
      fleet, ahead: 2_024,
      echo: HeartbeatExchange(
        sentAtMilliseconds: first.sentAt, receivedAtMilliseconds: answered.replied_at_milliseconds + 2_010))
    let again = try #require(
      try await client.post("/nodes/heartbeat", second.object).json(Answered.self).clock)
    fleet.clock.advance(by: 15)
    let third = try heartbeat(
      fleet, ahead: 2_024,
      echo: HeartbeatExchange(
        sentAtMilliseconds: second.sentAt, receivedAtMilliseconds: again.replied_at_milliseconds + 2_034))
    #expect(try await client.post("/nodes/heartbeat", third.object).status == .ok)
  }
  #expect(metrics.value(MetricCatalogue.nodeClockSamplesTotal, ["node": Fleet.mac, "result": "taken"]) == 2)
  #expect(
    metrics.value(MetricCatalogue.nodeClockSamplesTotal, ["node": Fleet.mac, "result": "reset"]) == nil)
  let estimate = try #require(coordinator.queue.clockOffsets.estimate(of: Fleet.mac))
  #expect(estimate.sample.lowest == 2_023)
}

/// A coordinator that holds no answer the echo names, as after a restart, measures nothing from it.
@Test(.timeLimit(.minutes(1))) func anEchoOfAnAnswerTheCoordinatorDoesNotHoldIsUnmatched() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application().test(.router) { client in
    let start = wholeMilliseconds(fleet.clock.now())
    let echo = HeartbeatExchange(sentAtMilliseconds: start - 15_000, receivedAtMilliseconds: start - 14_990)
    let answer = try await client.post("/nodes/heartbeat", try heartbeat(fleet, ahead: 0, echo: echo).object)
    #expect(answer.status == .ok)
  }
  #expect(coordinator.queue.clockOffsets.estimate(of: Fleet.mac) == nil)
  #expect(
    coordinator.queue.metrics.value(
      MetricCatalogue.nodeClockSamplesTotal, ["node": Fleet.mac, "result": "unmatched"]) == 1)
}

/// A refusal that carries rosters carries the times too, so a node whose clock was set back can still measure it;
/// one before its signatures are checked carries neither.
@Test(.timeLimit(.minutes(1))) func aHeartbeatsRefusalWithRostersSaysWhenTheCoordinatorReceivedIt()
  async throws
{
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application().test(.router) { client in
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    let stale = try await client.post(
      "/nodes/heartbeat", try heartbeat(fleet, ahead: 0, issuedAt: Fleet.start - 1).object)
    let refusal = try stale.json(Answered.self)
    #expect(refusal.reason == "stale_heartbeat")
    #expect(refusal.clock?.received_at_milliseconds == Fleet.start * 1_000)
    var forged = try fleet.heartbeat()
    forged[forged.count - 1] ^= 1
    let unchecked = try await client.post("/nodes/heartbeat", forged).json(Answered.self)
    #expect(unchecked.reason == "invalid_signature")
    #expect(unchecked.clock == nil)
  }
  #expect(coordinator.queue.clockOffsets.estimate(of: Fleet.mac) == nil)
}

/// Carried in a session, a heartbeat is answered with its times as outside one.
@Test(.timeLimit(.minutes(1))) func aHeartbeatInASessionIsAnsweredWithItsTimes() async throws {
  let scene = try await ServedScene()
  let fleet = scene.fleet
  fleet.clock.advance(by: 0.5)
  try await scene.application().test(.router) { client in
    let laptop = try await client.openSession(try scene.initiator())
    let answer = try #require(
      try await client.send(
        SessionRequest(
          method: "POST", path: "/nodes/heartbeat", contentType: signedObjectMediaType,
          body: try heartbeat(fleet, ahead: 0).object),
        in: laptop))
    #expect(answer.status == 200)
    let times = try #require(try JSONDecoder().decode(Answered.self, from: answer.body).clock)
    #expect(times.received_at_milliseconds == Fleet.start * 1_000 + 500)
  }
}
