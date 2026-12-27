import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A debug build's nodes can read their system clock at an offset, to inject a clock fault into a real process
// without changing the machine's clock (docs/operations.md, "Clock faults in development").

private let hour: Int64 = 3_600

/// The machine's clocks at `offset`, as a coordinator builds them on the state directory at `path`.
private func clocks(at offset: Int64, in path: String) throws -> NodeClocks {
  // The widest limit: the mark is seeded as the database opens, and a stalled setup must not start unconfirmed.
  var settings = ClockGuardSettings()
  settings.backwardsLimitSeconds = ClockGuardSettings.backwardsLimitRange.upperBound
  return try NodeClocks.machine(
    settings: settings, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval,
    systemClockOffsetSeconds: offset, inStateDirectory: path)
}

/// A state directory holding a development fleet's trust.
private func developmentDirectory() throws -> TemporaryDirectory {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  return directory
}

@Test(.timeLimit(.minutes(1)), arguments: [-hour, 0, hour, NodeClocks.systemClockOffsetRange.upperBound])
func theOffsetMovesRawTimeAlone(offset: Int64) throws {
  let directory = try developmentDirectory()
  let before = wholeSeconds(Date())
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: before + offset)
  let clockGuard = try clocks(at: offset, in: directory.path).clockGuard(on: database)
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
  let directory = try developmentDirectory()
  let database = try StateDatabase.open(
    clockNodeKind, in: directory.path, at: wholeSeconds(Date()) + hour)
  let ahead = try clocks(at: hour, in: directory.path).clockGuard(on: database)
  #expect(ahead.status.state == .ok)
  // Read before the flush: the ahead node's clock goes on, past what it wrote, if the runner stalls after it.
  let shown = ahead.status.highWater
  _ = try ahead.flush()
  let corrected = try clocks(at: 0, in: directory.path).clockGuard(on: database)
  #expect(corrected.status.state == .behind)
  #expect(corrected.status.highWater >= shown)
  #expect(corrected.status.behindSeconds > hour - 60)
}

@Test(.timeLimit(.minutes(1))) func aNegativeOffsetStartsBehindTheMark() throws {
  let directory = try developmentDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: wholeSeconds(Date()))
  #expect(try clocks(at: -hour, in: directory.path).clockGuard(on: database).status.state == .behind)
}

@Test(.timeLimit(.minutes(1))) func theRangeIsTenYearsEitherWay() {
  #expect(NodeClocks.systemClockOffsetRange == -315_360_000...315_360_000)
}

/// The offset clock is built only once the trust is checked, so none can be made unchecked.
@Test(.timeLimit(.minutes(1))) func anOffsetClockIsRefusedUnderAProductionFleetsTrust() throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .production).writeTrustFile(in: directory.path)
  #expect(throws: SystemClockOffsetRefusal.productionTrust) {
    try clocks(at: hour, in: directory.path)
  }
  #expect(
    SystemClockOffsetRefusal.productionTrust.description
      == "--clock-offset-seconds is for development fleets only; this node trusts a production fleet")
}

/// A worker not yet enrolled holds no trust, and is refused an offset until it does.
@Test(.timeLimit(.minutes(1))) func anOffsetClockIsRefusedWithoutTrust() throws {
  let directory = try TemporaryDirectory()
  #expect(throws: SystemClockOffsetRefusal.self) {
    try clocks(at: -hour, in: directory.path)
  }
}

@Test(.timeLimit(.minutes(1))) func noOffsetNeedsNoTrust() throws {
  let directory = try TemporaryDirectory()
  _ = try clocks(at: 0, in: directory.path)
}
