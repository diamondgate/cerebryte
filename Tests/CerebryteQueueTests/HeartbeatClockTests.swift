import CerebryteJobs
import CerebryteProtocol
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

/// `applied_reset` names the content hash of the latest reset the node applied, base64, 32 bytes.
@Test(.timeLimit(.minutes(1))) func aHeartbeatsClockMayNameTheResetItApplied() async throws {
  let harness = try Harness()
  let hash = Data(repeating: 7, count: 32).base64EncodedString()
  harness.clock.advance(by: 1)
  _ = try await harness.queue.heartbeat(
    try heartbeat(harness, clock: #"{"state":"ok","high_water":1800000000,"applied_reset":"\#(hash)"}"#))
  let short = Data(repeating: 7, count: 31).base64EncodedString()
  await expectRejection(.invalidBody("applied_reset is not a content hash")) {
    try await harness.queue.heartbeat(
      try heartbeat(harness, clock: #"{"state":"ok","high_water":1800000000,"applied_reset":"\#(short)"}"#))
  }
  await expectRejection(.body(.unknownField)) {
    try await harness.queue.heartbeat(
      try heartbeat(harness, clock: #"{"state":"ok","high_water":1800000000,"applied_reset":null}"#))
  }
}

// MARK: The stale-heartbeat exception

/// A node whose clock ran ahead, within the tolerance, is corrected behind its last heartbeat's mark, and a reset is
/// held for it: what the coordinator holds when a heartbeat signed during the excursion is withheld and sent late.
private struct Excursion {
  let harness: Harness
  let start: Int64
  let withheld: Data
  let reset: Data

  init() async throws {
    harness = try Harness(trust: .production)
    start = harness.clock.unixSeconds
    _ = try await harness.heartbeat(Fleet.mac)
    withheld = try harness.fleet.heartbeat(
      issuedAt: start + 100, clock: HeartbeatClock(state: .ok, highWater: start + 100))
    _ = try await harness.queue.heartbeat(
      try harness.fleet.heartbeat(
        issuedAt: start + 115, clock: HeartbeatClock(state: .ok, highWater: start + 115)))
    harness.clock.advance(by: 10)
    reset = try harness.fleet.clockReset(for: Fleet.mac, replaces: start + 115)
    _ = try await harness.queue.holdClockReset(reset, for: Fleet.mac)
    harness.clock.advance(by: 2)
  }

  /// A heartbeat the node signs now, after applying a reset whose content hash is `applied`.
  func corrected(applied: Data?) throws -> Data {
    try harness.fleet.heartbeat(
      clock: HeartbeatClock(state: .quarantined, highWater: start + 12, appliedReset: applied))
  }

  var reports: Int64 { get throws { try harness.scalar("SELECT count(*) FROM clock_reset_reports") } }
}

/// A heartbeat withheld from the excursion reports a lower mark, but names no reset applied: it is refused and the
/// exception is left for the node's heartbeat after the reset, which names it.
@Test(.timeLimit(.minutes(1))) func aWithheldExcursionHeartbeatTakesNoResetsStaleException() async throws {
  let excursion = try await Excursion()
  await expectRejection(.staleHeartbeat) { try await excursion.harness.queue.heartbeat(excursion.withheld) }
  #expect(try excursion.reports == 0)
  let applied = try SignedObject(parsing: excursion.reset).contentHash
  _ = try await excursion.harness.queue.heartbeat(try excursion.corrected(applied: applied))
  #expect(try excursion.reports == 1)
}

/// A corrected heartbeat that names no reset, or another, takes no exception.
@Test(.timeLimit(.minutes(1))) func aHeartbeatNamingNoHeldResetTakesNoStaleException() async throws {
  let excursion = try await Excursion()
  for applied in [nil, Data(repeating: 7, count: 32)] {
    await expectRejection(.staleHeartbeat) {
      try await excursion.harness.queue.heartbeat(try excursion.corrected(applied: applied))
    }
  }
  #expect(try excursion.reports == 0)
}
