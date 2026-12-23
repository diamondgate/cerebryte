import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A heartbeat reports its node's clock guard: its state and its mark, and the time it was signed at, inside the
// signature (docs/spec/job-spec.md, "heartbeat"). The member is required, and as strict as the rest of the body.

/// Every member of the fleet's default heartbeat body but `clock`.
private let capacityAndRunning =
  #""capacity":{"memory_bytes":17179869184,"cpu_millis":8000,"gpus":1,"macos_vm_slots":2},"running":[]"#

/// A heartbeat whose body is the fleet's default one with `clock` added as written.
private func heartbeat(_ harness: Harness, clock: String) throws -> Data {
  try harness.fleet.sign(
    .heartbeat, body: Data("{\(capacityAndRunning),\"clock\":\(clock)}".utf8), by: Fleet.mac)
}

/// The time a heartbeat signed now says it was signed at.
private func sentNow(_ harness: Harness) -> Int64 { harness.clock.unixSeconds * 1_000 + 250 }

/// No offset is judged from a header's whole second alone, so a heartbeat without `clock`, or whose `clock` does
/// not say when it was signed, is refused, and its node is not heard: no liveness, and no standing.
@Test(.timeLimit(.minutes(1))) func aHeartbeatWithoutTheTimeItWasSignedAtIsRefused() async throws {
  let harness = try Harness()
  for body in [
    "{\(capacityAndRunning)}",
    #"{\#(capacityAndRunning),"clock":{"state":"ok","high_water":1800000000}}"#,
    #"{\#(capacityAndRunning),"clock":{"state":"ok","high_water":1800000000,"last_exchange":{"sent_at_milliseconds":1799999985000,"received_at_milliseconds":1799999985020}}}"#,
  ] {
    await expectRejection(.body(.malformedBody)) {
      try await harness.queue.heartbeat(
        try harness.fleet.sign(.heartbeat, body: Data(body.utf8), by: Fleet.mac))
    }
  }
  #expect(try harness.scalar("SELECT count(*) FROM nodes") == 0)
  #expect(harness.queue.clockOffsets.standing(of: Fleet.mac) == nil)
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatMayReportItsClock() async throws {
  let harness = try Harness()
  _ = try await harness.queue.heartbeat(
    try heartbeat(
      harness,
      clock: #"{"state":"behind","high_water":1800003600,"sent_at_milliseconds":\#(sentNow(harness))}"#))
  _ = try await harness.queue.heartbeat(
    try harness.fleet.heartbeat(
      clock: HeartbeatClock(state: .ok, highWater: Fleet.start, sentAtMilliseconds: sentNow(harness))))
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatsClockIsAsStrictAsTheRestOfItsBody() async throws {
  let harness = try Harness()
  let sent = #""sent_at_milliseconds":\#(sentNow(harness))"#
  await expectRejection(.invalidBody("high_water out of range")) {
    try await harness.queue.heartbeat(
      try heartbeat(harness, clock: #"{"state":"ok","high_water":9007199254740992,\#(sent)}"#))
  }
  await expectRejection(.body(.unknownField)) {
    try await harness.queue.heartbeat(
      try heartbeat(
        harness, clock: #"{"state":"ok","high_water":1800000000,\#(sent),"offset_milliseconds":3}"#))
  }
  for clock in [
    "null",
    #"{"state":"fast","high_water":1800000000,\#(sent)}"#, #"{"state":"ok",\#(sent)}"#,
    #"{"high_water":1800000000,\#(sent)}"#,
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
  let sent = #""sent_at_milliseconds":\#(sentNow(harness))"#
  _ = try await harness.queue.heartbeat(
    try heartbeat(
      harness, clock: #"{"state":"ok","high_water":1800000000,"applied_reset":"\#(hash)",\#(sent)}"#))
  let short = Data(repeating: 7, count: 31).base64EncodedString()
  await expectRejection(.invalidBody("applied_reset is not a content hash")) {
    try await harness.queue.heartbeat(
      try heartbeat(
        harness, clock: #"{"state":"ok","high_water":1800000000,"applied_reset":"\#(short)",\#(sent)}"#))
  }
  await expectRejection(.body(.unknownField)) {
    try await harness.queue.heartbeat(
      try heartbeat(harness, clock: #"{"state":"ok","high_water":1800000000,"applied_reset":null,\#(sent)}"#))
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
    withheld = try harness.fleet.heartbeat(issuedAt: start + 100)
    _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(issuedAt: start + 115))
    harness.clock.advance(by: 10)
    reset = try harness.fleet.clockReset(for: Fleet.mac, replaces: start + 115)
    _ = try await harness.queue.holdClockReset(reset, for: Fleet.mac)
    harness.clock.advance(by: 2)
  }

  /// A heartbeat the node signs now, after applying a reset whose content hash is `applied`.
  func corrected(applied: Data?) throws -> Data {
    try harness.fleet.heartbeat(
      clock: HeartbeatClock(
        state: .quarantined, highWater: start + 12, appliedReset: applied,
        sentAtMilliseconds: sentNow(harness)))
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
