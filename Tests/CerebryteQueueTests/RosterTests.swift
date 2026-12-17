import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// MARK: - Loading at start

@Test(.timeLimit(.minutes(1))) func aCheckpointThatFailsAtLoadIsNotHeldAndIsRaised() async throws {
  let harness = try Harness(published: false)
  let store = RosterStore(database: harness.database, trust: harness.fleet.fleetTrust, clock: harness.clock)
  let held = try #require(store.adopt(sequence: [harness.fleet.roster.encoded], onto: nil).held)
  _ = try store.adoptCheckpoint(try harness.fleet.checkpoint(of: held.head), onto: held)
  try harness.database.withConnection { connection in
    var object = try #require(try connection.row("SELECT object FROM roster_checkpoint") { try $0.blob(0) })
    object[object.count - 1] ^= 0x01
    try connection.run("UPDATE roster_checkpoint SET object = ?1", [.blob(object)])
  }
  let loaded = try await harness.queue.loadRoster()
  #expect(loaded.held?.head.rosterVersion == 1)
  #expect(loaded.held?.checkpoint == nil)
  #expect(harness.alerts.all == [.rosterCheckpointRefused(reason: "invalid_signature", source: .load)])
  #expect(harness.roster.current?.roster.contentHash == harness.fleet.roster.contentHash)
}
