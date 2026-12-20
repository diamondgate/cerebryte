import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// The coordinator's own identity, pinned in the queue database once its enrollment adopts it
// (docs/spec/enrollment.md, "The coordinator").

private let requestID = UUID(
  uuid: (0x1A, 0x2B, 0x3C, 0x4D, 0x5E, 0x6F, 0x4A, 0x1B, 0x8C, 0x2D, 0x3E, 0x4F, 0x5A, 0x6B, 0x7C, 0x8D))

// The tests pin a node of the test fleet's genesis roster: the queue pins only an identity its roster lists.
private let listed = Fleet.mac

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theCoordinatorHasNoIdentityUntilOneIsPinned() async throws {
  let harness = try Harness()
  #expect(try await harness.queue.coordinatorIdentity() == nil)
  let key = harness.fleet.key(listed)
  let pinned = try await harness.queue.pinCoordinatorIdentity(
    nodeID: listed, publicKey: key.publicKey, requestID: requestID)
  let expected = CoordinatorIdentity(
    nodeID: listed, publicKey: key.publicKey.rawRepresentation, requestID: requestID,
    pinnedAt: harness.clock.unixSeconds)
  #expect(pinned == .pinned(expected))
  #expect(try await harness.queue.coordinatorIdentity() == expected)
  #expect(await harness.queue.coordinatorStanding(of: expected) == .current)
}

/// How a roster lists an identity is worked out from the roster alone, as the queue does, so a caller holding the
/// roster needs no turn of the queue.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStandingIsReadFromTheRosterAlone() throws {
  let harness = try Harness()
  let key = harness.fleet.key(listed).publicKey.rawRepresentation
  let roster = harness.fleet.roster
  let now = harness.clock.unixSeconds
  #expect(CoordinatorStanding(of: listed, publicKey: key, in: roster, at: now) == .current)
  #expect(CoordinatorStanding(of: listed, publicKey: key, in: nil, at: now) == .rosterUnavailable)
  #expect(CoordinatorStanding(of: "unlisted", publicKey: key, in: roster, at: now) == .notListed)
  #expect(CoordinatorStanding(of: listed, publicKey: Data([1]), in: roster, at: now) == .keyMismatch)
  let suspended = try harness.fleet.successor(of: roster) { document in
    for index in document.identities.indices where document.identities[index].id == listed {
      document.identities[index].status = .suspended
    }
  }
  #expect(CoordinatorStanding(of: listed, publicKey: key, in: suspended, at: now) == .notActive)
}

/// The queue pins only an identity its current roster lists, active and unexpired, under the key pinned: one
/// revoked, suspended or expired since the enrollment adopted it, or never listed, is not pinned.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyAnIdentityTheRosterListsAsCurrentIsPinned() async throws {
  let unpublished = try Harness(published: false)
  #expect(
    try await unpublished.queue.pinCoordinatorIdentity(
      nodeID: listed, publicKey: unpublished.fleet.key(listed).publicKey, requestID: requestID)
      == .notCurrent(.rosterUnavailable))

  let harness = try Harness()
  let key = harness.fleet.key(listed).publicKey
  #expect(
    try await harness.queue.pinCoordinatorIdentity(
      nodeID: "coordinator-1", publicKey: key, requestID: requestID) == .notCurrent(.notListed))
  #expect(
    try await harness.queue.pinCoordinatorIdentity(
      nodeID: listed, publicKey: try SoftwareCompositeSigningKey().publicKey, requestID: requestID)
      == .notCurrent(.keyMismatch))
  let changes: [(inout RosterDocument) -> Void] = [
    { $0.setStatus(.suspended, of: listed) }, { $0.setStatus(.revoked, of: listed) },
    { $0.setExpiry(Fleet.start - 1, of: listed) },
  ]
  for change in changes {
    let harness = try Harness()
    let next = try harness.fleet.successor(of: harness.fleet.roster, change)
    harness.roster.replace(with: RosterHolder.Trust(roster: next, highestEpochSeen: next.document.epoch))
    #expect(
      try await harness.queue.pinCoordinatorIdentity(nodeID: listed, publicKey: key, requestID: requestID)
        == .notCurrent(.notActive))
    #expect(try await harness.queue.coordinatorIdentity() == nil)
  }
  #expect(try await harness.queue.coordinatorIdentity() == nil)
}

/// How the current roster lists an identity pinned before it changed, for the coordinator's start to report.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theStandingOfThePinnedIdentityFollowsTheRoster() async throws {
  let harness = try Harness()
  guard
    case .pinned(let pinned) = try await harness.queue.pinCoordinatorIdentity(
      nodeID: listed, publicKey: harness.fleet.key(listed).publicKey, requestID: requestID)
  else {
    Issue.record("the identity was not pinned")
    return
  }
  let next = try harness.fleet.successor(of: harness.fleet.roster) { $0.setStatus(.revoked, of: listed) }
  harness.roster.replace(with: RosterHolder.Trust(roster: next, highestEpochSeen: next.document.epoch))
  #expect(await harness.queue.coordinatorStanding(of: pinned) == .notActive)
}

/// The same identity again is answered as pinned, so a step retried after a restart finds it done; any other is
/// refused, and the pinned one stays.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyTheIdentityPinnedIsPinnedAgain() async throws {
  let harness = try Harness()
  let key = harness.fleet.key(listed)
  let pinned = try await harness.queue.pinCoordinatorIdentity(
    nodeID: listed, publicKey: key.publicKey, requestID: requestID)
  harness.clock.advance(by: 10)
  #expect(
    try await harness.queue.pinCoordinatorIdentity(
      nodeID: listed, publicKey: key.publicKey, requestID: requestID) == pinned)
  let other = harness.fleet.key(Fleet.otherMac)
  let attempts: [(String, CompositePublicKey, UUID)] = [
    (Fleet.otherMac, other.publicKey, requestID), (listed, other.publicKey, requestID),
    (listed, key.publicKey, UUID()),
  ]
  for (nodeID, publicKey, request) in attempts {
    await expectRejection(.conflictingResubmission) {
      try await harness.queue.pinCoordinatorIdentity(nodeID: nodeID, publicKey: publicKey, requestID: request)
    }
  }
  #expect(try await harness.queue.coordinatorIdentity().map(CoordinatorPinning.pinned) == pinned)
}

/// Nothing changes the pinned identity in the database, the coordinator included, and it has one slot.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func thePinnedIdentityIsFixedInTheDatabase() async throws {
  let harness = try Harness()
  _ = try await harness.queue.pinCoordinatorIdentity(
    nodeID: listed, publicKey: harness.fleet.key(listed).publicKey, requestID: requestID)
  let pinned = try await harness.queue.coordinatorIdentity()
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE coordinator_identity SET node_id = 'coordinator-2'") },
    { try $0.run("DELETE FROM coordinator_identity") },
    {
      try $0.run(
        """
        INSERT INTO coordinator_identity (slot, node_id, public_key, request_id, pinned_at)
        VALUES (2, 'x', x'00', ?1, 0)
        """, [.blob(Data(count: 16))])
    },
    // A replace deletes the row it conflicts with without firing a delete trigger: refused before it starts.
    {
      try $0.run(
        """
        INSERT OR REPLACE INTO coordinator_identity (slot, node_id, public_key, request_id, pinned_at)
        VALUES (1, 'coordinator-2', x'00', ?1, 0)
        """, [.blob(Data(count: 16))])
    },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try harness.database.withConnection(change) }
  }
  #expect(try harness.scalar("SELECT count(*) FROM coordinator_identity") == 1)
  #expect(try await harness.queue.coordinatorIdentity() == pinned)
}

/// A restart finds the identity pinned.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func thePinnedIdentityOutlivesARestart() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let key = fleet.key(listed)
  let pinned: CoordinatorPinning
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
    pinned = try await queue.pinCoordinatorIdentity(
      nodeID: listed, publicKey: key.publicKey, requestID: requestID)
  }
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
  #expect(try await queue.coordinatorIdentity().map(CoordinatorPinning.pinned) == pinned)
}

extension RosterDocument {
  fileprivate mutating func setStatus(_ status: IdentityStatus, of id: String) {
    for index in identities.indices where identities[index].id == id { identities[index].status = status }
  }

  fileprivate mutating func setExpiry(_ expires: Int64, of id: String) {
    for index in identities.indices where identities[index].id == id { identities[index].expires = expires }
  }
}
