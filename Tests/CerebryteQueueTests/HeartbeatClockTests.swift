import CerebryteJobs
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A heartbeat may report its node's clock guard: its state and its mark, inside the signature (docs/spec/job-queue.md,
// "Heartbeat"). The member is optional, and as strict as the rest of the body.

/// A heartbeat whose body is the fleet's default one with `clock` added as written.
private func heartbeat(_ harness: Harness, clock: String) throws -> Data {
  let plain = String(
    decoding: try harness.fleet.encode(HeartbeatBody(capacity: Fleet.defaultCapacity, running: [])),
    as: UTF8.self)
  let body = "\(plain.dropLast()),\"clock\":\(clock)}"
  return try harness.fleet.sign(.heartbeat, body: Data(body.utf8), by: Fleet.mac)
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatMayReportItsClock() async throws {
  let harness = try Harness()
  _ = try await harness.queue.heartbeat(
    try heartbeat(harness, clock: #"{"state":"behind","high_water":1800003600}"#))
  _ = try await harness.queue.heartbeat(
    try harness.fleet.heartbeat(clock: HeartbeatClock(state: .ok, highWater: Fleet.start)))
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatsClockIsAsStrictAsTheRestOfItsBody() async throws {
  let harness = try Harness()
  await expectRejection(.invalidBody("high_water out of range")) {
    try await harness.queue.heartbeat(
      try heartbeat(harness, clock: #"{"state":"ok","high_water":9007199254740992}"#))
  }
  await expectRejection(.body(.unknownField)) {
    try await harness.queue.heartbeat(
      try heartbeat(harness, clock: #"{"state":"ok","high_water":1800000000,"offset_milliseconds":3}"#))
  }
  await expectRejection(.body(.unknownField)) {
    try await harness.queue.heartbeat(try heartbeat(harness, clock: "null"))
  }
  for clock in [
    #"{"state":"fast","high_water":1800000000}"#, #"{"state":"ok"}"#, #"{"high_water":1800000000}"#,
  ] {
    await expectRejection(.body(.malformedBody)) {
      try await harness.queue.heartbeat(try heartbeat(harness, clock: clock))
    }
  }
}
