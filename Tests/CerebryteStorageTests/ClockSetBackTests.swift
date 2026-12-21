import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A reset a node never received, replayed to it once its clock is set back to agree with the reset, would lower the
// mark into the past. Within one boot the guard refuses a reset when the system clock has gone back, against the
// monotonic clock, since the node fell behind (docs/spec/time.md, "Reset").

/// A reset signed `age` seconds ago by the node's system clock as it reads now, so it agrees and has not expired.
private func current(_ corrected: CorrectedNode, age: Int64 = 0) throws -> ClockReset {
  try corrected.reset(issuedAt: corrected.node.system.unixSeconds - age)
}

@Test(.timeLimit(.minutes(1))) func aResetIsRefusedWhenTheClockWasSetBackSinceTheNodeFellBehind() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  corrected.node.pass(1_000)
  corrected.node.step(-1_000)
  #expect(corrected.node.state == .behind)
  #expect(throws: ClockResetRefusal.clockSetBack) { try corrected.apply(try current(corrected)) }
  #expect(corrected.node.state == .behind)
  _ = try corrected.node.clockGuard.flush()
  #expect(try !corrected.node.events().contains { $0.hasPrefix("reset_applied") })
}

/// The system clock may lag the monotonic clock by the backwards limit and by what a time service slews in the time,
/// at the drift drain rate: 5 s and 500 parts per million by default.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(1_000, 5, true), (1_000, 6, false), (3_000, 6, true), (3_000, 7, false)]
    as [(Int64, Int64, Bool)])
func aClockLaggingByTheLimitAndTheSlewIsNoSetBack(elapsed: Int64, lag: Int64, applied: Bool) throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  corrected.node.pass(elapsed)
  corrected.node.step(-lag)
  let reset = try current(corrected)
  if applied {
    try corrected.apply(reset)
    #expect(corrected.node.state == .quarantined)
  } else {
    #expect(throws: ClockResetRefusal.clockSetBack) { try corrected.apply(reset) }
  }
}

/// A clock stepped forward while the node is behind, short of its mark, as a time service bringing it to true time
/// does, is no set back.
@Test(.timeLimit(.minutes(1))) func aClockSteppedForwardWhileBehindIsNoSetBack() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  corrected.node.pass(100)
  corrected.node.step(600)
  #expect(corrected.node.state == .behind)
  try corrected.apply(try current(corrected))
  #expect(corrected.node.state == .quarantined)
}

/// Stepping the clock past the mark and back before the step settles does not start the count again: the node fell
/// behind before it.
@Test(.timeLimit(.minutes(1))) func aStepPastTheMarkAndBackHidesNoSetBack() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  corrected.node.pass(1_000)
  corrected.node.step(3_700)
  #expect(corrected.node.state == .unconfirmed)
  corrected.node.pass(10)
  corrected.node.step(-3_700 - 1_010)
  #expect(corrected.node.state == .behind)
  #expect(throws: ClockResetRefusal.clockSetBack) { try corrected.apply(try current(corrected)) }
}

/// A reset of `mark`, signed by `fleet` at the system clock now, verified.
private func reset(_ fleet: Fleet, replacing mark: Int64) throws -> ClockReset {
  let encoded = try fleet.clockReset(for: Fleet.mac, replaces: mark, issuedAt: fleet.clock.unixSeconds)
  let verifier = ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: fleet.clock)
  return ClockReset(try verifier.verify(encoded, current: fleet.roster, highestEpochSeen: 1))
}

private func apply(_ reset: ClockReset, to node: GuardedNode) throws(ClockResetRefusal) {
  try node.clockGuard.applyReset(reset, nodeID: Fleet.mac, agreementLimit: .seconds(5))
}

/// A node fallen behind and stopped within `boot`: its fleet, whose clock is the node's system clock, and its mark.
private func stoppedBehind(in directory: TemporaryDirectory, boot: ManualBootClock) throws -> (Fleet, Int64) {
  let corrected = try CorrectedNode(in: directory, boot: boot)
  _ = try corrected.node.clockGuard.flush()
  return (corrected.fleet, corrected.mark)
}

/// Within one boot the count outlives restarts: the mark is written, while the node is behind, with the clocks read
/// when it fell behind.
@Test(.timeLimit(.minutes(1))) func aClockSetBackWhileTheNodeWasStoppedIsCaughtWithinOneBoot() throws {
  let directory = try TemporaryDirectory()
  let boot = ManualBootClock()
  let (fleet, mark) = try stoppedBehind(in: directory, boot: boot)
  for _ in 0..<2 {
    // Stopped for 1 000 s, then started again: the second start reads the mark the first wrote.
    fleet.clock.advance(by: 1_000)
    boot.advance(by: .seconds(1_000))
    let restarted = try GuardedNode(in: directory, system: fleet.clock, boot: boot)
    #expect(restarted.state == .behind)
    _ = try restarted.clockGuard.flush()
  }
  fleet.clock.advance(by: -2_000)
  do {
    let restarted = try GuardedNode(in: directory, system: fleet.clock, boot: boot)
    #expect(restarted.state == .behind)
    #expect(throws: ClockResetRefusal.clockSetBack) {
      try apply(try reset(fleet, replacing: mark), to: restarted)
    }
  }
  // Time that passed while stopped is no set back.
  fleet.clock.advance(by: 2_000)
  let caughtUp = try GuardedNode(in: directory, system: fleet.clock, boot: boot)
  try apply(try reset(fleet, replacing: mark), to: caughtUp)
  #expect(caughtUp.state == .quarantined)
}

/// A clock set back while the node runs is still seen after restarts within the boot: each start writes the clocks
/// read when the node fell behind again, not its own reading.
@Test(.timeLimit(.minutes(1))) func aClockSetBackWhileRunningIsCaughtAfterRestarts() throws {
  let directory = try TemporaryDirectory()
  let boot = ManualBootClock()
  let fleet: Fleet
  let mark: Int64
  do {
    let corrected = try CorrectedNode(in: directory, boot: boot)
    corrected.node.pass(1_000)
    corrected.node.step(-1_000)
    _ = try corrected.node.clockGuard.flush()
    (fleet, mark) = (corrected.fleet, corrected.mark)
  }
  for _ in 0..<2 {
    let restarted = try GuardedNode(in: directory, system: fleet.clock, boot: boot)
    #expect(throws: ClockResetRefusal.clockSetBack) {
      try apply(try reset(fleet, replacing: mark), to: restarted)
    }
    _ = try restarted.clockGuard.flush()
  }
}

/// After a reboot nothing says how far the clock went back while the node was down: a reset is applied. The risk
/// this leaves is in docs/spec/time.md, "Reset".
@Test(.timeLimit(.minutes(1))) func afterARebootASetBackIsNotSeen() throws {
  let directory = try TemporaryDirectory()
  let boot = ManualBootClock()
  let (fleet, mark) = try stoppedBehind(in: directory, boot: boot)
  fleet.clock.advance(by: -1_000)
  boot.reboot()
  let restarted = try GuardedNode(in: directory, system: fleet.clock, boot: boot)
  #expect(restarted.state == .behind)
  try apply(try reset(fleet, replacing: mark), to: restarted)
  #expect(restarted.state == .quarantined)
}

/// The stored drift bucket's level, in milliseconds.
private func storedDrift(of node: GuardedNode) throws -> Int64? {
  try ClockMarkStore(database: node.database).load()?.writtenAt.driftMilliseconds
}

/// The mark written while behind carries the clocks read when the node fell behind, so a restart drains the drift
/// bucket by the time since then; the level written makes up for it, and a restart within the boot goes on with the
/// level the node had.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aRestartWhileBehindGoesOnWithTheDriftTheNodeHad(restarted: Bool) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  let node: GuardedNode
  if restarted {
    do { _ = try fallenBehindWithDrift(in: directory, system: system, boot: boot).clockGuard.flush() }
    node = try GuardedNode(in: directory, system: system, boot: boot)
    #expect(node.state == .behind)
  } else {
    node = try fallenBehindWithDrift(in: directory, system: system, boot: boot)
  }
  // Stepped to the mark and passing it, which ends the count, so the mark is written with the node's own level.
  node.step(1_000)
  node.pass(1)
  #expect(node.state == .ok)
  _ = try node.clockGuard.flush()
  #expect(try storedDrift(of: node) == 2_000)
}

/// A node whose bucket held 3 s when it fell behind, and which has been behind for 2 000 s: at 500 parts per million
/// that drains 1 s.
private func fallenBehindWithDrift(
  in directory: TemporaryDirectory, system: ManualClock, boot: ManualBootClock
) throws -> GuardedNode {
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  node.slew(10, ppm: 300_000)
  node.step(-3_000)
  #expect(node.state == .behind)
  node.pass(2_000)
  return node
}

/// The count goes on for as long as the mark stands: a clock stepped to within the limit of the mark, which is taken
/// at once, or to the mark itself, and back has still gone back since the node fell behind. A reset withheld while
/// the node was behind is refused, however long ago true time expired it.
@Test(.timeLimit(.minutes(1)), arguments: [(3, ClockState.holding), (0, .ok)] as [(Int64, ClockState)])
func aStepToTheMarkAndBackHidesNoSetBack(short: Int64, at state: ClockState) throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  let withheld = try corrected.reset(issuedAt: corrected.raw)
  corrected.node.pass(1_000)
  corrected.node.step(corrected.mark - short - corrected.node.system.unixSeconds)
  #expect(corrected.node.state == state)
  corrected.node.step(corrected.raw + 10 - (corrected.mark - short))
  #expect(corrected.node.state == .behind)
  #expect(throws: ClockResetRefusal.clockSetBack) { try corrected.apply(withheld) }
  #expect(corrected.node.clockGuard.status.highWater == corrected.mark)
}

/// The count ends once the mark is raised past the one the node fell behind of, by a step within the limit or by
/// one that settles: a reset of the old mark no longer matches, and the count starts again behind the new one.
@Test(.timeLimit(.minutes(1)), arguments: [(1, 0), (100, 121)] as [(Int64, Int64)])
func aMarkRaisedPastEndsTheCount(past: Int64, settling: Int64) throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  let withheld = try corrected.reset(issuedAt: corrected.raw)
  corrected.node.pass(1_000)
  corrected.node.step(corrected.mark + past - corrected.node.system.unixSeconds)
  corrected.node.pass(settling)
  #expect(corrected.node.state == .ok)
  let raised = corrected.node.clockGuard.status.highWater
  #expect(raised > corrected.mark)
  corrected.node.step(corrected.raw + 10 - corrected.node.system.unixSeconds)
  #expect(corrected.node.state == .behind)
  #expect(throws: ClockResetRefusal.markMismatch) { try corrected.apply(withheld) }
  try corrected.apply(try corrected.reset(replaces: raised, issuedAt: corrected.node.system.unixSeconds))
  #expect(corrected.node.state == .quarantined)
}

/// A node that came back within the limit of its mark writes it with the clocks read when it fell behind, so a
/// restart within the boot keeps the count.
@Test(.timeLimit(.minutes(1))) func aRestartWhileHoldingKeepsTheCount() throws {
  let directory = try TemporaryDirectory()
  let boot = ManualBootClock()
  let fleet: Fleet
  let (mark, raw): (Int64, Int64)
  let withheld: ClockReset
  do {
    let corrected = try CorrectedNode(in: directory, boot: boot)
    withheld = try corrected.reset(issuedAt: corrected.raw)
    corrected.node.pass(1_000)
    corrected.node.step(corrected.mark - 3 - corrected.node.system.unixSeconds)
    #expect(corrected.node.state == .holding)
    _ = try corrected.node.clockGuard.flush()
    (fleet, mark, raw) = (corrected.fleet, corrected.mark, corrected.raw)
  }
  let restarted = try GuardedNode(in: directory, system: fleet.clock, boot: boot)
  #expect(restarted.state == .holding)
  restarted.step(raw + 10 - (mark - 3))
  #expect(restarted.state == .behind)
  #expect(throws: ClockResetRefusal.clockSetBack) { try apply(withheld, to: restarted) }
}

/// A reset ends the count: a node that falls behind the mark the reset set counts again from then.
@Test(.timeLimit(.minutes(1))) func aResetEndsTheCount() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  try corrected.apply(try current(corrected))
  try corrected.node.clockGuard.completeQuarantine()
  corrected.node.pass(100)
  let lowered = corrected.node.clockGuard.status.highWater
  corrected.node.step(-1_000)
  #expect(corrected.node.state == .behind)
  try corrected.apply(try corrected.reset(replaces: lowered, issuedAt: corrected.node.system.unixSeconds))
  #expect(corrected.node.state == .quarantined)
}
