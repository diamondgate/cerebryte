import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

/// A reset is verified, two signatures for each signer, for anyone who can reach the API: on the caller's task, not
/// the queue's, so a flood of them holds up no other request, as publishing a roster does not. This test calls it
/// with no `await`, which only compiles while it is.
@Test(.timeLimit(.minutes(1))) func aClockResetIsVerifiedOffTheQueue() throws {
  let harness = try Harness(trust: .production)
  let reset = try harness.fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 3_600)
  #expect(try harness.queue.verifyClockReset(reset, for: Fleet.mac).body.nodeID == Fleet.mac)
  #expect(throws: QueueRejection.pathBodyMismatch) {
    try harness.queue.verifyClockReset(reset, for: Fleet.linux)
  }
}
