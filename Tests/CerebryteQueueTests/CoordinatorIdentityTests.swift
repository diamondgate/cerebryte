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

@Test(.timeLimit(.minutes(1))) func theCoordinatorHasNoIdentityUntilOneIsPinned() async throws {
  let harness = try Harness()
  #expect(try await harness.queue.coordinatorIdentity() == nil)
  let key = try SoftwareCompositeSigningKey()
  let pinned = try await harness.queue.pinCoordinatorIdentity(
    nodeID: "coordinator-1", publicKey: key.publicKey, requestID: requestID)
  let expected = CoordinatorIdentity(
    nodeID: "coordinator-1", publicKey: key.publicKey.rawRepresentation, requestID: requestID,
    pinnedAt: harness.clock.unixSeconds)
  #expect(pinned == expected)
  #expect(try await harness.queue.coordinatorIdentity() == expected)
}

/// The same identity again is answered as pinned, so a step retried after a restart finds it done; any other is
/// refused, and the pinned one stays.
@Test(.timeLimit(.minutes(1))) func onlyTheIdentityPinnedIsPinnedAgain() async throws {
  let harness = try Harness()
  let key = try SoftwareCompositeSigningKey()
  let pinned = try await harness.queue.pinCoordinatorIdentity(
    nodeID: "coordinator-1", publicKey: key.publicKey, requestID: requestID)
  harness.clock.advance(by: 10)
  #expect(
    try await harness.queue.pinCoordinatorIdentity(
      nodeID: "coordinator-1", publicKey: key.publicKey, requestID: requestID) == pinned)
  let other = try SoftwareCompositeSigningKey()
  let attempts: [(String, CompositePublicKey, UUID)] = [
    ("coordinator-2", key.publicKey, requestID), ("coordinator-1", other.publicKey, requestID),
    ("coordinator-1", key.publicKey, UUID()),
  ]
  for (nodeID, publicKey, request) in attempts {
    await expectRejection(.conflictingResubmission) {
      try await harness.queue.pinCoordinatorIdentity(nodeID: nodeID, publicKey: publicKey, requestID: request)
    }
  }
  #expect(try await harness.queue.coordinatorIdentity() == pinned)
}

/// Nothing changes the pinned identity in the database, the coordinator included, and it has one slot.
@Test(.timeLimit(.minutes(1))) func thePinnedIdentityIsFixedInTheDatabase() async throws {
  let harness = try Harness()
  _ = try await harness.queue.pinCoordinatorIdentity(
    nodeID: "coordinator-1", publicKey: try SoftwareCompositeSigningKey().publicKey, requestID: requestID)
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE coordinator_identity SET node_id = 'coordinator-2'") },
    { try $0.run("DELETE FROM coordinator_identity") },
    {
      try $0.run(
        "INSERT INTO coordinator_identity (slot, node_id, public_key, request_id, pinned_at) VALUES (2, 'x', x'00', ?1, 0)",
        [.blob(Data(count: 16))])
    },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try harness.database.withConnection(change) }
  }
  #expect(try harness.scalar("SELECT count(*) FROM coordinator_identity") == 1)
}

/// A restart finds the identity pinned.
@Test(.timeLimit(.minutes(1))) func thePinnedIdentityOutlivesARestart() async throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let key = try SoftwareCompositeSigningKey()
  let pinned: CoordinatorIdentity
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
    pinned = try await queue.pinCoordinatorIdentity(
      nodeID: "coordinator-1", publicKey: key.publicKey, requestID: requestID)
  }
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start + 10)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock())
  #expect(try await queue.coordinatorIdentity() == pinned)
}
