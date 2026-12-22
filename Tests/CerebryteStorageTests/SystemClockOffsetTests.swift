import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A debug build's nodes can read their system clock at an offset, to inject a clock fault into a real process
// without changing the machine's clock (docs/operations.md, "Clock faults in development").

private let hour: Int64 = 3_600

/// The machine's clocks at `offset`, as a coordinator builds them.
private func clocks(at offset: Int64) -> NodeClocks {
  NodeClocks.machine(
    settings: .defaults, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval,
    systemClockOffsetSeconds: offset)
}

@Test(.timeLimit(.minutes(1)), arguments: [-hour, 0, hour, NodeClocks.systemClockOffsetRange.upperBound])
func theOffsetMovesRawTimeAlone(offset: Int64) throws {
  let directory = try TemporaryDirectory()
  let before = wholeSeconds(Date())
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: before + offset)
  let clockGuard = try clocks(at: offset).clockGuard(on: database)
  let raw = wholeSeconds(clockGuard.rawClock.now())
  let after = wholeSeconds(Date())
  #expect(raw >= before + offset)
  #expect(raw <= after + offset)
  #expect(clockGuard.status.state == .ok)
  // The monotonic clock is the machine's own: it counts the time since the guard was made, not the offset.
  #expect(clockGuard.elapsed < .seconds(60))
}

/// A clock that was ahead and is then corrected: the same state directory, started again without the offset.
@Test(.timeLimit(.minutes(1))) func aNodeStartedAgainWithoutItsOffsetIsBehindItsMark() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(
    clockNodeKind, in: directory.path, at: wholeSeconds(Date()) + hour)
  let ahead = try clocks(at: hour).clockGuard(on: database)
  #expect(ahead.status.state == .ok)
  _ = try ahead.flush()
  let corrected = try clocks(at: 0).clockGuard(on: database)
  #expect(corrected.status.state == .behind)
  #expect(corrected.status.highWater >= ahead.status.highWater - 1)
  #expect(corrected.status.behindSeconds > hour - 60)
}

@Test(.timeLimit(.minutes(1))) func aNegativeOffsetStartsBehindTheMark() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: wholeSeconds(Date()))
  #expect(try clocks(at: -hour).clockGuard(on: database).status.state == .behind)
}

@Test(.timeLimit(.minutes(1))) func theRangeIsTenYearsEitherWay() {
  #expect(NodeClocks.systemClockOffsetRange == -315_360_000...315_360_000)
}

@Test(.timeLimit(.minutes(1))) func anOffsetIsTakenUnderADevelopmentFleetsTrust() throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  try NodeClocks.checkSystemClockOffset(hour, inStateDirectory: directory.path)
  try NodeClocks.checkSystemClockOffset(-hour, inStateDirectory: directory.path)
}

@Test(.timeLimit(.minutes(1))) func anOffsetIsRefusedUnderAProductionFleetsTrust() throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .production).writeTrustFile(in: directory.path)
  #expect(throws: SystemClockOffsetRefusal.productionTrust) {
    try NodeClocks.checkSystemClockOffset(hour, inStateDirectory: directory.path)
  }
  #expect(
    SystemClockOffsetRefusal.productionTrust.description
      == "--clock-offset-seconds is for development fleets only; this node trusts a production fleet")
}

/// A worker not yet enrolled holds no trust, and is refused an offset until it does.
@Test(.timeLimit(.minutes(1))) func anOffsetIsRefusedWithoutTrust() throws {
  let directory = try TemporaryDirectory()
  #expect(throws: SystemClockOffsetRefusal.self) {
    try NodeClocks.checkSystemClockOffset(hour, inStateDirectory: directory.path)
  }
}

@Test(.timeLimit(.minutes(1))) func noOffsetNeedsNoTrust() throws {
  let directory = try TemporaryDirectory()
  try NodeClocks.checkSystemClockOffset(0, inStateDirectory: directory.path)
}
