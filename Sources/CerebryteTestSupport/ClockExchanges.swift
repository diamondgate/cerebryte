import CerebryteJobs
import CerebryteQueue
import Foundation

extension JobQueue {
  /// Completes one heartbeat exchange with `node`, whose clock agrees with `clock`, as the coordinator's API
  /// completes one from a node's first two heartbeats since a start, and carries out each move of its standing. A
  /// node heard since the coordinator started is offered no work until an exchange measures its clock within the
  /// refuse limit (docs/spec/time.md, "Limits"), so a test that heartbeats only through the queue does this before
  /// the node claims. The fleet's limits judge it, a vault node's too: an offset this small is within either. The
  /// monotonic clock is taken to read as long since the fleet's start as the raw clock does, as the tests' own
  /// exchanges take it.
  public func completeClockExchange(of node: String, agreeingWith clock: ManualClock) {
    let sentAt = Int64((clock.now().timeIntervalSince1970 * 1_000).rounded(.down))
    let limits = clockOffsetLimits.limits(vaultNode: false)
    var echo: HeartbeatExchange?
    for signed in [sentAt, sentAt + 16] {
      let receivedAt = signed + 5
      if let moved = clockOffsets.exchanged(
        by: node,
        reporting: HeartbeatClock(
          state: .ok, highWater: clock.unixSeconds, sentAtMilliseconds: signed, lastExchange: echo),
        receivedAt: receivedAt, repliedAt: receivedAt + 1,
        at: .milliseconds(receivedAt - Fleet.start * 1_000),
        limits: limits)
      {
        clockStandingChanged(moved)
      }
      echo = HeartbeatExchange(sentAtMilliseconds: signed, receivedAtMilliseconds: receivedAt + 11)
    }
  }
}
