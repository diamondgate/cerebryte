import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

/// Stalls of each of a reading's samples past the spread limit, so the reading runs out of tries: each stall is time
/// passing on every clock.
private let exhaustingStalls: [Duration] = [.seconds(8), .seconds(8), .seconds(8), .seconds(8)]

/// How many rows `node`'s event log holds.
private func eventCount(of node: GuardedNode) throws -> Int64 {
  try node.database.withConnection { connection in
    try connection.row("SELECT count(*) FROM clock_events") { try $0.integer(0) } ?? 0
  }
}

/// A starved process whose readings alternate between running out of tries and coming back within the spread limit
/// flaps between `unconfirmed` and `ok` at each pair: 100 such pairs add one spell to the event log, two rows,
/// whether each change is written at the next reading or all of them at once.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aLongFlappingSpellAddsABoundedNumberOfRows(writtenAtEachReading: Bool) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  _ = try node.clockGuard.checkpoint()
  let before = try eventCount(of: node)
  for _ in 1...100 {
    node.reads.stall(exhaustingStalls, .afterReading)
    _ = node.now
    if writtenAtEachReading { _ = try node.clockGuard.checkpoint() }
    _ = node.now
    if writtenAtEachReading { _ = try node.clockGuard.checkpoint() }
  }
  _ = try node.clockGuard.checkpoint()

  let added = try eventCount(of: node) - before
  #expect(added == 2)
}
