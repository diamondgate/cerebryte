import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import cerebryte_dev

// `cerebryte-dev clock reset` (docs/cli.md): a `clock-reset` signed by the development key, naming the newest
// signed roster, which a node under the development fleet's trust verifies as it would a vault's.

private func fleet() throws -> (root: TemporaryDirectory, state: TemporaryDirectory, directory: String) {
  let root = try TemporaryDirectory()
  let state = try TemporaryDirectory()
  let directory = root.file("fleet")
  _ = try DevelopmentFleet.initialize(
    fleetDirectory: directory, coordinatorStateDirectory: state.path, at: Fleet.start)
  return (root, state, directory)
}

/// Verifies `reset` as a node under the fleet's trust would, against the signed roster at `path`.
private func verify(_ reset: Data, state: String, roster path: String) throws -> VerifiedClockReset {
  let trust = try FleetTrustFile.load(from: state)
  let clock = ManualClock(Fleet.start)
  let roster = try trust.rosterVerifier(clock: clock, replayStore: InMemoryReplayStore())
    .verify(try Data(contentsOf: URL(fileURLWithPath: path)), current: nil, highestEpochSeen: 0)
  return try ClockResetVerifier(fleetID: trust.fleetID, trust: trust.rosters, clock: clock)
    .verify(reset, current: roster, highestEpochSeen: 1)
}

@Test(.timeLimit(.minutes(1))) func aResetIsSignedByTheDevelopmentKeyUnderTheNewestRoster() throws {
  let made = try fleet()
  let encoded = try DevelopmentFleet.signClockReset(
    fleetDirectory: made.directory, nodeID: "vault-1", replacesHighWater: Fleet.start + 86_400,
    reason: "clock ran a day ahead", at: Fleet.start + 5)
  let reset = try verify(encoded, state: made.state.path, roster: "\(made.directory)/roster-1.cbo")
  #expect(reset.acceptedUnderDevelopmentKey)
  #expect(
    reset.body
      == ClockResetBody(
        nodeID: "vault-1", replacesHighWater: Fleet.start + 86_400, reason: "clock ran a day ahead"))
  let header = reset.object.header
  #expect(header.issuedAt == Fleet.start + 5)
  #expect(header.expiresAt == Fleet.start + 5 + ClockResetVerifier.maximumLifetime)
  #expect(header.rosterVersion == 1)
}

/// After a status change the reset names roster version 2, the one the fleet's nodes then hold.
@Test(.timeLimit(.minutes(1))) func aResetNamesTheNewestSignedRoster() throws {
  let made = try fleet()
  _ = try DevelopmentFleet.setStatus(
    fleetDirectory: made.directory, id: "console-1", status: .suspended, at: Fleet.start + 1)
  let encoded = try DevelopmentFleet.signClockReset(
    fleetDirectory: made.directory, nodeID: "vault-1", replacesHighWater: Fleet.start, reason: "test",
    at: Fleet.start + 2)
  #expect(try SignedObject(parsing: encoded).header.rosterVersion == 2)
}

/// A node the roster does not list, an identity of another kind than a node, which keeps no mark, or a body that
/// breaks its rules, is not signed. A coordinator is listed as a node.
@Test(.timeLimit(.minutes(1))) func aResetForNoListedNodeOrWithABadBodyIsNotSigned() throws {
  let made = try fleet()
  #expect(throws: DevelopmentFleetError.identityNotListed("linux-1")) {
    try DevelopmentFleet.signClockReset(
      fleetDirectory: made.directory, nodeID: "linux-1", replacesHighWater: Fleet.start, reason: "test",
      at: Fleet.start)
  }
  #expect(throws: DevelopmentFleetError.identityNotANode("console-1", kind: "console")) {
    try DevelopmentFleet.signClockReset(
      fleetDirectory: made.directory, nodeID: "console-1", replacesHighWater: Fleet.start, reason: "test",
      at: Fleet.start)
  }
  for (mark, reason) in [(Fleet.start, ""), (Fleet.start, "caf\u{E9}"), (-1, "test")] {
    #expect(throws: DevelopmentFleetError.invalidClockReset) {
      try DevelopmentFleet.signClockReset(
        fleetDirectory: made.directory, nodeID: "vault-1", replacesHighWater: mark, reason: reason,
        at: Fleet.start)
    }
  }
}
