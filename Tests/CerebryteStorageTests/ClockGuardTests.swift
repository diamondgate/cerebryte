import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteStorage

/// A node database with a replay store and the clock mark, as a node's will have; "CLCK" in the header.
let clockNodeKind = DatabaseKind(
  name: "node", applicationID: 0x434C_434B,
  migrations: SQLiteReplayStore.migrations + ClockMarkStore.migrations)

/// A node's clock guard on its state database. The system clock is the Mac's, kept across restarts; each start
/// has a monotonic clock of its own, as each process does.
struct GuardedNode {
  let system: ManualClock
  let boot: ManualBootClock
  let monotonic: ManualSleepClock
  /// The system clock as the guard reads it, whose reads a test can stall: a stall is time passing on every clock.
  let reads: StallingClock
  let database: Database
  let clockGuard: ClockGuard

  /// - Parameter boot: the machine's boot clock; a new one, the default, is a reboot since the last start.
  /// - Parameter startStalls: stalls of the first reads, the start's among them, each after the system clock is read.
  init(
    in directory: TemporaryDirectory, system: ManualClock, boot: ManualBootClock = ManualBootClock(),
    settings: ClockGuardSettings = .defaults,
    markWriteInterval: Duration = ClockGuard.workerMarkWriteInterval,
    kind: DatabaseKind = clockNodeKind, startStalls: [Duration] = []
  ) throws {
    self.system = system
    self.boot = boot
    let monotonic = ManualSleepClock()
    self.monotonic = monotonic
    reads = StallingClock(system) { stall in
      system.advance(by: stall)
      boot.advance(by: stall)
      monotonic.advance(by: stall)
    }
    reads.stall(startStalls, .afterReading)
    database = try StateDatabase.open(kind, in: directory.path, at: system.unixSeconds)
    clockGuard = try ClockGuard(
      store: ClockMarkStore(database: database), system: reads, monotonic: monotonic, boot: boot,
      settings: settings, markWriteInterval: markWriteInterval)
  }

  /// Time passes: every clock moves on, and the node reads its clock, as a running node does all the time.
  func pass(_ seconds: Int64) {
    system.advance(by: TimeInterval(seconds))
    boot.advance(by: .seconds(seconds))
    monotonic.advance(by: .seconds(seconds))
    _ = clockGuard.clock.now()
  }

  /// The system clock runs `ppm` parts per million fast for `seconds` of monotonic time, as a time service slews
  /// it, and the node reads its clock.
  func slew(_ seconds: Int64, ppm: Double) {
    system.advance(by: TimeInterval(seconds) * (1 + ppm / 1_000_000))
    boot.advance(by: .seconds(seconds))
    monotonic.advance(by: .seconds(seconds))
    _ = clockGuard.clock.now()
  }

  /// The system clock is stepped by a fraction of a second or more: it alone moves, and the node reads its clock.
  func step(seconds: TimeInterval) {
    system.advance(by: seconds)
    _ = clockGuard.clock.now()
  }

  /// The system clock is stepped: it alone moves, and the node reads its clock.
  func step(_ seconds: Int64) {
    system.advance(by: TimeInterval(seconds))
    _ = clockGuard.clock.now()
  }

  /// Guarded time, in whole seconds.
  var now: Int64 { wholeSeconds(clockGuard.clock.now()) }

  var state: ClockState { clockGuard.status.state }

  /// The drift bucket as stored, in milliseconds, after the pending events and the mark are written.
  func storedBucketMilliseconds() throws -> Int64 {
    _ = try clockGuard.flush()
    return try database.withConnection { connection in
      try connection.row("SELECT drift_ms FROM clock_mark WHERE slot = 1") { try $0.integer(0) } ?? 0
    }
  }

  /// The mark as stored: its high water and whether a quarantine is pending.
  func storedMark() throws -> StoredMarkRow? {
    try database.withConnection { connection in
      try connection.row("SELECT high_water, quarantined FROM clock_mark WHERE slot = 1") {
        StoredMarkRow(highWater: try $0.integer(0), quarantined: try $0.integer(1) == 1)
      }
    }
  }

  /// Each stored event as "event from to", leaving out the parts it does not have.
  func events() throws -> [String] {
    try database.withConnection { connection in
      try connection.rows("SELECT event, from_state, to_state FROM clock_events ORDER BY sequence") { row in
        [try row.text(0), try row.optionalText(1), try row.optionalText(2)].compactMap { $0 }
          .joined(separator: " ")
      }
    }
  }

  /// A verifier of objects addressed to the coordinator, judging time by `clock`, with this node's replay store.
  func verifier(clock: any VerifyingClock) -> SignedObjectVerifier {
    SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: Fleet.fleetID, audiences: [audience], minimumSuite: .compositeMLDSA65ECDSAP256),
      clock: clock, replayStore: SQLiteReplayStore(database: database))
  }
}

/// A machine's boot clock moved by hand: time since boot, asleep included, and which boot it is.
final class ManualBootClock: BootClock {
  private let state = Mutex((id: UUID().uuidString, elapsed: Duration.seconds(1000)))

  func now() -> BootReading? { state.withLock { BootReading(bootID: $0.id, elapsed: $0.elapsed) } }

  func advance(by duration: Duration) { state.withLock { $0.elapsed += duration } }

  func reboot() { state.withLock { $0 = (id: UUID().uuidString, elapsed: .seconds(30)) } }
}

struct StoredMarkRow: Equatable {
  let highWater: Int64
  let quarantined: Bool
}

private let audience = "coordinator"

/// A heartbeat by `node`, issued now by the fleet's clock: the raw clock, as a signer reads it.
private func heartbeat(in fleet: Fleet, by node: String = Fleet.mac) throws -> Data {
  try fleet.sign(.heartbeat, body: Data("{}".utf8), by: node, lifetime: 60, audience: audience)
}

// MARK: - The clock turned back past an expiry

/// The issue's first check: a clock turned back past an object's expiry, after its replay record has lapsed and
/// been pruned, does not make the object acceptable again; nor after a restart.
@Test(.timeLimit(.minutes(1))) func anObjectPastItsExpiryIsNotAcceptedAgainOnceTheClockIsTurnedBack() throws {
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  let first = try heartbeat(in: fleet)
  do {
    let node = try GuardedNode(in: directory, system: fleet.clock)
    let verifier = node.verifier(clock: node.clockGuard.clock)
    _ = try verifier.verify(first, expecting: .heartbeat, signers: fleet.roster, highestEpochSeen: 1)
    // Past its expiry and the tolerance, then the tolerance again: its replay record lapses, and the next
    // object's insert prunes it.
    node.pass(60 + 2 * SignedObjectVerifier.clockTolerance + 1)
    _ = try verifier.verify(
      try heartbeat(in: fleet), expecting: .heartbeat, signers: fleet.roster, highestEpochSeen: 1)
    #expect(
      try node.database.withConnection {
        try $0.row("SELECT count(*) FROM replay_entries") { try $0.integer(0) }
      }
        == 1)
    node.step(-(60 + 2 * SignedObjectVerifier.clockTolerance + 1))
    // On the raw clock it would pass every check again.
    _ = try node.verifier(clock: node.system).check(
      first, expecting: .heartbeat, signers: fleet.roster, highestEpochSeen: 1)
    #expect(throws: SignedObjectRejection.expired) {
      try verifier.verify(first, expecting: .heartbeat, signers: fleet.roster, highestEpochSeen: 1)
    }
    #expect(node.state == .behind)
    _ = try node.clockGuard.flush()
  }
  let restarted = try GuardedNode(in: directory, system: fleet.clock)
  #expect(restarted.state == .behind)
  #expect(throws: SignedObjectRejection.expired) {
    try restarted.verifier(clock: restarted.clockGuard.clock).verify(
      first, expecting: .heartbeat, signers: fleet.roster, highestEpochSeen: 1)
  }
}

/// The issue's second check: a signer that has expired is not valid again with the clock turned back, even for an
/// object its key signs at the turned-back time.
@Test(.timeLimit(.minutes(1))) func anExpiredSignerIsNotTreatedAsValidOnceTheClockIsTurnedBack() throws {
  let fleet = try Fleet()
  let expiring = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].expires = Fleet.start + 100
    }
  }
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: fleet.clock)
  let verifier = node.verifier(clock: node.clockGuard.clock)
  node.pass(200)
  #expect(throws: SignedObjectRejection.signerExpired) {
    try verifier.verify(
      try heartbeat(in: fleet), expecting: .heartbeat, signers: expiring, highestEpochSeen: 1)
  }
  node.step(-150)
  let signedWhenTurnedBack = try heartbeat(in: fleet)
  _ = try node.verifier(clock: node.system).check(
    signedWhenTurnedBack, expecting: .heartbeat, signers: expiring, highestEpochSeen: 1)
  #expect(throws: SignedObjectRejection.signerExpired) {
    try verifier.verify(signedWhenTurnedBack, expecting: .heartbeat, signers: expiring, highestEpochSeen: 1)
  }
}

/// The mark records this node's own clock only: an object dated ahead of it, within the tolerance, never raises
/// it.
@Test(.timeLimit(.minutes(1))) func theMarkFollowsOnlyTheNodesOwnClock() throws {
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: fleet.clock)
  let ahead = try fleet.sign(
    .heartbeat, body: Data("{}".utf8), by: Fleet.mac, issuedAt: Fleet.start + 100, audience: audience)
  _ = try node.verifier(clock: node.clockGuard.clock).verify(
    ahead, expecting: .heartbeat, signers: fleet.roster, highestEpochSeen: 1)
  _ = try node.clockGuard.flush()
  #expect(node.now == Fleet.start)
  #expect(try node.storedMark()?.highWater == Fleet.start)
}

// MARK: - Backwards steps

@Test(.timeLimit(.minutes(1))) func smallBackwardsStepsAreAbsorbedWhileGuardedTimeStandsStill() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  #expect(node.now == Fleet.start + 10)
  node.step(-5)
  #expect(node.state == .holding)
  #expect(!node.state.refusesWork)
  #expect(node.now == Fleet.start + 10)
  node.pass(3)
  #expect(node.now == Fleet.start + 10)
  #expect(
    node.clockGuard.status == ClockStatus(state: .holding, highWater: Fleet.start + 10, behindSeconds: 2))
  node.pass(2)
  #expect(node.state == .ok)
  node.pass(1)
  #expect(node.now == Fleet.start + 11)
}

/// A node leaves `behind` only a second inside the limit, so a clock hovering at the limit does not flap.
@Test(.timeLimit(.minutes(1)), arguments: [5, 20] as [Int64])
func aBackwardsStepBeyondTheLimitRefusesWorkUntilTheSystemClockCatchesUp(limit: Int64) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(
    in: directory, system: ManualClock(Fleet.start),
    settings: clockSettings(limit: limit, settle: 120))
  node.pass(100)
  node.step(-limit)
  #expect(node.state == .holding)
  node.step(-1)
  #expect(node.state == .behind)
  #expect(node.state.refusesWork)
  #expect(node.now == Fleet.start + 100)
  node.pass(1)
  #expect(node.state == .behind)
  node.pass(1)
  #expect(node.state == .holding)
  #expect(!node.state.refusesWork)
  node.step(-1)
  #expect(node.state == .holding)
  node.pass(limit)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 100)
  node.pass(1)
  #expect(node.now == Fleet.start + 101)
}

/// A node with its clock set back starts, and refuses work until its clock catches up, without anyone's help.
@Test(.timeLimit(.minutes(1))) func aNodeStartsWithItsClockSetBackAndRecoversByItself() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(600)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: -300)
  let node = try GuardedNode(in: directory, system: system)
  #expect(
    node.clockGuard.status == ClockStatus(state: .behind, highWater: Fleet.start + 600, behindSeconds: 300))
  #expect(node.now == Fleet.start + 600)
  node.pass(300)
  #expect(node.state == .ok)
  _ = try node.clockGuard.flush()
  #expect(
    try node.events() == [
      "started ok", "started behind", "state_changed behind ok",
    ])
}

// MARK: - Forward steps

@Test(.timeLimit(.minutes(1)), arguments: [120, 30] as [Int64])
func aForwardStepIsAdoptedOnlyAfterSettling(settle: Int64) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(
    in: directory, system: ManualClock(Fleet.start),
    settings: clockSettings(limit: 5, settle: settle))
  node.pass(10)
  node.step(1000)
  // The old timeline goes on at the monotonic clock's pace, and no new work is taken.
  #expect(node.now == Fleet.start + 10)
  #expect(node.state == .unconfirmed)
  #expect(node.state.refusesWork)
  node.pass(settle - 1)
  #expect(node.now == Fleet.start + 10 + settle - 1)
  #expect(node.state == .unconfirmed)
  _ = try node.clockGuard.flush()
  #expect(try node.storedMark()?.highWater == Fleet.start + 10 + settle - 1)
  node.pass(1)
  #expect(node.now == Fleet.start + 1010 + settle)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.flush().map(\.kind) == [.stepAdopted, .stateChanged])
  #expect(
    try node.events() == [
      "started ok", "stepped_forward", "state_changed ok unconfirmed", "step_adopted",
      "state_changed unconfirmed ok",
    ])
}

@Test(.timeLimit(.minutes(1))) func aForwardStepWithinTheLimitIsAdoptedAtOnce() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.step(4)
  #expect(node.now == Fleet.start + 14)
  #expect(node.state == .ok)
}

/// A step of exactly the limit is a step, as is a start exactly the limit ahead of its mark after a reboot.
@Test(.timeLimit(.minutes(1))) func aForwardStepOfExactlyTheLimitSettlesBeforeItIsAdopted() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(10)
    node.step(5)
    #expect(node.state == .unconfirmed)
    #expect(node.now == Fleet.start + 10)
    #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started, .steppedForward, .stateChanged])
    node.pass(120)
    #expect(node.state == .ok)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 5)
  let node = try GuardedNode(in: directory, system: system)
  #expect(node.state == .unconfirmed)
}

@Test(.timeLimit(.minutes(1))) func aForwardStepUndoneBeforeItSettlesIsNeverAdopted() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.step(3600)
  #expect(node.state == .unconfirmed)
  node.pass(60)
  node.step(-3600)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 60)
  node.pass(120)
  #expect(node.now == Fleet.start + 180)
  _ = try node.clockGuard.flush()
  #expect(try node.storedMark()?.highWater == Fleet.start + 180)
}

@Test(.timeLimit(.minutes(1))) func anotherStepWhileSettlingStartsTheSettlingAgain() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.step(1000)
  node.pass(100)
  node.step(500)
  node.pass(100)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 200)
  node.pass(20)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 1720)
}

/// Within one boot, the boot clock tells time that passed while the node was stopped from a step: the time is
/// adopted at once, and the gap recorded.
@Test(.timeLimit(.minutes(1))) func timeThatPassedWhileStoppedIsAdoptedWithinOneBoot() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 3600)
  boot.advance(by: .seconds(3600))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 3600)
  let events = try node.clockGuard.checkpoint()
  #expect(events.map(\.kind) == [.started])
  #expect(events.first?.seconds == 3600)
}

/// Within one boot, a system clock that jumped ahead while the node was stopped is a step: the old timeline goes on
/// from where the boot clock puts it, and the new time is adopted only once it settles.
@Test(.timeLimit(.minutes(1))) func aClockThatJumpedAheadWhileStoppedSettlesBeforeItIsAdopted() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 3620)
  boot.advance(by: .seconds(20))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 30)
  let events = try node.clockGuard.checkpoint()
  #expect(events.map(\.kind) == [.started, .steppedForward])
  #expect(events.map(\.to) == [.unconfirmed, nil])
  #expect(events.map(\.seconds) == [3620, 3600])
  node.pass(119)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 149)
  node.pass(1)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 3750)
}

/// A restart within one boot while a step settles goes on settling: the mark is written with the time the node
/// trusts, the old timeline, not the stepped system clock, so the restart sees the step again.
@Test(.timeLimit(.minutes(1))) func aRestartWhileAStepSettlesGoesOnSettlingWithinOneBoot() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    node.step(86_400)
    #expect(node.state == .unconfirmed)
    _ = try node.clockGuard.checkpoint()
  }
  system.advance(by: 2)
  boot.advance(by: .seconds(2))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 12)
  let events = try node.clockGuard.checkpoint()
  #expect(events.map(\.kind) == [.started, .steppedForward])
  #expect(events.last?.seconds == 86_400)
  #expect(try node.storedMark()?.highWater == Fleet.start + 12)
}

/// After a reboot, time that passed cannot be told from a step: a system clock further ahead of the mark than the
/// limit settles before it is adopted, and the mark does not move meanwhile but at the monotonic clock's pace.
@Test(.timeLimit(.minutes(1))) func afterARebootAClockAheadOfTheMarkSettlesBeforeItIsAdopted() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 3600)
  boot.reboot()
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start)
  let events = try node.clockGuard.checkpoint()
  #expect(events.map(\.kind) == [.started, .startUnconfirmed])
  #expect(events.map(\.seconds) == [3600, 3600])
  node.pass(119)
  #expect(node.now == Fleet.start + 119)
  #expect(try node.storedMark()?.highWater == Fleet.start)
  node.pass(1)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 3720)
}

@Test(.timeLimit(.minutes(1))) func afterARebootAClockWithinTheLimitOfTheMarkIsAdopted() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  do {
    let node = try GuardedNode(in: directory, system: system)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 4)
  let node = try GuardedNode(in: directory, system: system)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 4)
}

/// The mark is written with the system clock and the boot clock read together, so the next start in the same
/// boot can compare them.
@Test(.timeLimit(.minutes(1))) func theMarkIsWrittenWithTheBootClock() throws {
  let directory = try TemporaryDirectory()
  let boot = ManualBootClock()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start), boot: boot)
  node.pass(7)
  _ = try node.clockGuard.flush()
  let written = try node.database.withConnection { connection in
    try connection.row("SELECT written_at_ms, boot_id, boot_elapsed_ms FROM clock_mark") {
      (try $0.integer(0), try $0.text(1), try $0.integer(2))
    }
  }
  #expect(written?.0 == (Fleet.start + 7) * 1000)
  #expect(written?.1 == boot.now()?.bootID)
  #expect(written?.2 == 1_007_000)
}

// MARK: - Creeping forward steps

/// Forward steps each under the limit are caught once together they reach it: 4.9 s every 64 s, a step at each
/// poll of a time service, at the second. The second step is not adopted, and the new time settles as after one
/// large step.
@Test(.timeLimit(.minutes(1))) func creepingStepsUnderTheLimitAreCaughtOnceTheyAddUpToIt() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(64)
  node.step(seconds: 4.9)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 68)
  node.pass(64)
  node.step(seconds: 4.9)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 132)
  let events = try node.clockGuard.flush()
  #expect(events.map(\.kind) == [.started, .driftDetected, .stateChanged])
  #expect(events.dropFirst().first?.seconds == 9)
  node.pass(119)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 247)
  node.pass(1)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 257)
}

/// A step and its undo leave the bucket as it was: creeping steps between them still add up. A hundred cycles of a
/// 4.9 s creep, a 100 s step and its undo, which would walk the clock nearly 8 minutes ahead if each undo emptied
/// the bucket, keep guarded time within the first creep of true time.
@Test(.timeLimit(.minutes(1))) func aStepAndItsUndoLeaveTheDriftBucketAsItWas() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  var elapsed: Int64 = 0
  var furthestAhead: Int64 = 0
  var kinds: [ClockEvent.Kind] = []
  for _ in 0..<100 {
    node.pass(64)
    node.step(seconds: 4.9)
    node.pass(2)
    node.step(100)
    node.pass(2)
    node.step(-100)
    elapsed += 68
    furthestAhead = max(furthestAhead, node.now - (Fleet.start + elapsed))
    kinds += try node.clockGuard.checkpoint().map(\.kind)
  }
  #expect(kinds.contains(.driftDetected))
  #expect(furthestAhead <= 4)
}

/// A step past the limit undone only in part adopts the rest, which the bucket is charged as a creeping step of that
/// size would be. With no time passing, cycles of a `forward` step and a `back` one are caught at the undo whose
/// charges, `forward - back` each, reach the limit: the `caughtAt`th, `ceil(limit / (forward - back))`. Guarded time
/// leads true time by the charges adopted before it, under the limit, and no further while the cycles go on.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (ClockGuardSettings.defaults, 10.0, 6.0, 2),
    (ClockGuardSettings.defaults, 6.0, 5.4, 9),
    (clockSettings(limit: 1, settle: 120, spread: 250), 1.5, 1.2, 4),
    (clockSettings(limit: 1, settle: 120, spread: 250), 2.0, 1.25, 2),
  ] as [(ClockGuardSettings, TimeInterval, TimeInterval, Int)])
func cyclesOfAStepUndoneInPartAreCaughtAsCreepingSteps(
  settings: ClockGuardSettings, forward: TimeInterval, back: TimeInterval, caughtAt: Int
) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start), settings: settings)
  node.pass(10)
  _ = try node.clockGuard.checkpoint()
  let limit = TimeInterval(settings.backwardsLimitSeconds)
  let charge = forward - back
  var furthestAhead: TimeInterval = 0
  for cycle in 1...(caughtAt + 3) {
    node.step(seconds: forward)
    furthestAhead = max(furthestAhead, guardedSeconds(node) - 10)
    node.step(seconds: -back)
    furthestAhead = max(furthestAhead, guardedSeconds(node) - 10)
    #expect(node.state == (cycle < caughtAt ? .ok : .unconfirmed), "cycle \(cycle)")
    let detected = try node.clockGuard.checkpoint().contains { $0.kind == .driftDetected }
    #expect(try node.storedBucketMilliseconds() < settings.backwardsLimitSeconds * 1000, "cycle \(cycle)")
    #expect(detected == (cycle == caughtAt), "cycle \(cycle)")
  }
  #expect(furthestAhead < limit)
  #expect(abs(furthestAhead - TimeInterval(caughtAt - 1) * charge) < 0.001)
  #expect(abs(guardedSeconds(node) - 10 - TimeInterval(caughtAt - 1) * charge) < 0.001)
}

/// Twenty-five cycles of a 10 s step and a 6 s undo, which once walked guarded time 100 s ahead of true time with the
/// node `ok`, are caught at the second undo: guarded time holds at the first cycle's 4 s lead until true time catches
/// up, and the node stays `unconfirmed` while the cycles go on.
@Test(.timeLimit(.minutes(1))) func twentyFiveCyclesOfAStepAndAPartialUndoDoNotWalkGuardedTimeAhead() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  for _ in 0..<25 {
    node.step(10)
    node.step(-6)
  }
  node.pass(1)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 14)
  #expect(try node.clockGuard.flush().filter { $0.kind == .driftDetected }.count == 1)
}

/// The charge outlives a restart within one boot, whether the node stops after an undo or while the next step
/// settles: the cycle after it is caught at its undo, and guarded time leads by the first cycle's 4 s.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func cyclesOfAStepUndoneInPartAreCaughtAcrossARestart(whileSettling: Bool) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    node.step(10)
    node.step(-6)
    #expect(node.state == .ok)
    if whileSettling { node.step(10) }
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 10)
  boot.advance(by: .seconds(10))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == (whileSettling ? .unconfirmed : .ok))
  if !whileSettling { node.step(10) }
  node.step(-6)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.flush().contains { $0.kind == .driftDetected })
  #expect(node.now == Fleet.start + 24)
}

/// An undo back below the mark charges nothing, and credits nothing either, however long it took: a 4 s creep, a
/// step, and an undo 3 s below the mark leave the bucket at 4 s, less what drained, so a creep back to the mark and
/// 1.5 s past it are caught, guarded time leading by the first creep alone.
@Test(.timeLimit(.minutes(1)), arguments: [0, 2] as [Int64])
func anUndoBelowTheMarkCreditsTheBucketNothing(pause: Int64) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.step(4)
  node.step(10)
  #expect(node.state == .unconfirmed)
  // Time passes before the undo's reading, the undo's own monotonic time.
  node.system.advance(by: TimeInterval(pause))
  node.boot.advance(by: .seconds(pause))
  node.monotonic.advance(by: .seconds(pause))
  node.step(-13)
  node.step(3 - pause)
  #expect(node.state == .ok)
  node.step(seconds: 1.5)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().contains { $0.kind == .driftDetected })
  #expect(node.now == Fleet.start + 14)
}

/// An undo is charged its advance past the mark when the mark is ahead of the old timeline. A step taken while
/// `holding`, 4 s behind the mark, and undone to 4.5 s past it charges 4.5 s, not the 8.5 s it is past the system
/// clock's old path. After a creep is caught, the bucket holds the creep the mark adopted, 3 s, and an undo to
/// 1.5 s past the mark is charged 1.5 s, not the 4.5 s it is past the timeline without the creep: the bucket is
/// 4.5 s and the node `ok`.
@Test(.timeLimit(.minutes(1))) func anUndoIsChargedPastTheLaterOfTheOldTimelineAndTheMark() throws {
  do {
    let directory = try TemporaryDirectory()
    let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
    node.pass(10)
    node.step(seconds: -4)
    #expect(node.state == .holding)
    node.step(10)
    #expect(node.state == .unconfirmed)
    node.step(seconds: -1.5)
    #expect(node.state == .ok)
    #expect(try node.clockGuard.checkpoint().allSatisfy { $0.kind != .driftDetected })
    #expect(guardedSeconds(node) == 14.5)
  }
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.step(3)
  node.step(3)
  #expect(try node.clockGuard.checkpoint().filter { $0.kind == .driftDetected }.map(\.seconds) == [6])
  node.step(seconds: -1.5)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().allSatisfy { $0.kind != .driftDetected })
  #expect(try node.storedBucketMilliseconds() == 4_500)
  #expect(guardedSeconds(node) == 14.5)
}

/// The bucket drains while a step settles, as it would have with the node `ok` all that time: an undo is charged
/// what the system clock ran ahead of the old timeline over the whole settle, so it drains over the whole settle
/// too. A clock slewed at the drain rate through an hour's settle, with the bucket 3.5 s full, and then brought back
/// in full is not caught.
@Test(.timeLimit(.minutes(1))) func anUndoDrainsTheBucketOverTheWholeSettle() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(
    in: directory, system: ManualClock(Fleet.start), settings: clockSettings(limit: 5, settle: 3600))
  node.pass(10)
  node.step(seconds: 3.5)
  node.step(3600)
  #expect(node.state == .unconfirmed)
  for _ in 0..<359 { node.slew(10, ppm: 500) }
  #expect(node.state == .unconfirmed)
  node.step(-3600)
  node.pass(1)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.flush().allSatisfy { $0.kind != .driftDetected })
}

/// The settle drains once: an undo read 1000 s after its step, with no reading between, drains 0.5 s at the default
/// rate, not twice that. A 4.6 s creep, the step, and an undo 1.2 s past the old timeline fill the bucket to 5.3 s,
/// which is caught.
@Test(.timeLimit(.minutes(1))) func anUndoDrainsItsSettleOnce() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.step(seconds: 4.6)
  node.step(10)
  #expect(node.state == .unconfirmed)
  node.system.advance(by: 1000)
  node.boot.advance(by: .seconds(1000))
  node.monotonic.advance(by: .seconds(1000))
  node.step(seconds: -8.8)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().filter { $0.kind == .driftDetected }.map(\.seconds) == [5])
}

/// A step undone in full charges the bucket at most what its readings may mismeasure, under one spread: a creeping
/// step that leaves the bucket under the limit after it is not caught.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (ClockGuardSettings.defaults, nil, 4.9),
    (clockSettings(limit: 1, settle: 120, spread: 250), StallingClock.Point.beforeReading, 0.7),
    (clockSettings(limit: 1, settle: 120, spread: 250), StallingClock.Point.afterReading, 0.7),
  ] as [(ClockGuardSettings, StallingClock.Point?, TimeInterval)])
func aStepUndoneInFullChargesTheBucketNoMoreThanItsReadingsMismeasure(
  settings: ClockGuardSettings, stall: StallingClock.Point?, creep: TimeInterval
) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start), settings: settings)
  node.pass(10)
  node.step(3600)
  #expect(node.state == .unconfirmed)
  node.pass(60)
  if let stall { node.reads.stall([.milliseconds(settings.readSpreadMilliseconds)], stall) }
  node.step(-3600)
  #expect(node.state == .ok)
  node.pass(10)
  node.step(seconds: creep)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.flush().allSatisfy { $0.kind != .driftDetected })
}

/// A creep caught and then turned back to true time is not caught again: the bucket keeps only the creep the mark
/// adopted, under the limit, not the one it caught, so the reading back at true time is an undo, charged nothing.
/// Guarded time never falls behind true time by more than a spread, and leads by no more than the creep adopted,
/// until true time reaches the mark, within one mark write interval.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (ClockGuardSettings.defaults, 3.0), (clockSettings(limit: 1, settle: 120, spread: 250), 0.6),
  ] as [(ClockGuardSettings, TimeInterval)])
func aCaughtCreepTurnedBackIsNotCaughtAgain(settings: ClockGuardSettings, creep: TimeInterval) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start), settings: settings)
  node.pass(10)
  node.step(seconds: creep)
  node.step(seconds: creep)
  #expect(try node.clockGuard.checkpoint().filter { $0.kind == .driftDetected }.count == 1)
  node.step(seconds: -2 * creep)
  let spread = TimeInterval(settings.readSpreadMilliseconds) / 1000
  let interval = ClockGuard.workerMarkWriteInterval.components.seconds
  var detected = 0
  var okAfter: Int64?
  var furthestBehind: TimeInterval = 0
  var furthestAhead: TimeInterval = 0
  for second in 0...(2 * settings.stepSettleSeconds) {
    if second > 0 { node.pass(1) }
    let lead = guardedSeconds(node) - TimeInterval(10 + second)
    furthestBehind = max(furthestBehind, -lead)
    furthestAhead = max(furthestAhead, lead)
    detected += try node.clockGuard.checkpoint().filter { $0.kind == .driftDetected }.count
    if okAfter == nil, node.state == .ok { okAfter = second }
  }
  #expect(detected == 0)
  #expect(try #require(okAfter) <= interval)
  #expect(furthestBehind <= spread)
  #expect(furthestAhead <= creep + 0.001)
  #expect(furthestAhead < TimeInterval(settings.backwardsLimitSeconds))
}

/// A start that catches a creep made while the node was stopped keeps only the creep adopted before it in the
/// bucket, drained by the time stopped, not the creep it caught: 3 s less 5 ms, not the 5.995 s that caught it.
@Test(.timeLimit(.minutes(1))) func aStartThatCatchesACreepKeepsOnlyTheAdoptedCreepInTheBucket() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    node.step(3)
    #expect(try node.storedBucketMilliseconds() == 3_000)
  }
  system.advance(by: 13)
  boot.advance(by: .seconds(10))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().filter { $0.kind == .driftDetected }.map(\.seconds) == [5])
  #expect(try node.storedBucketMilliseconds() == 2_995)
}

/// A start within the boot that adopts a creep under the limit, made while the node was stopped, counts it into the
/// bucket: 4 s, after 1 s stopped. The next such restart brings the bucket to the limit, and is caught.
@Test(.timeLimit(.minutes(1))) func aStartThatAdoptsACreepCountsIt() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    #expect(try node.storedBucketMilliseconds() == 0)
  }
  system.advance(by: 5)
  boot.advance(by: .seconds(1))
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    #expect(node.state == .ok)
    #expect(try node.storedBucketMilliseconds() == 4_000)
  }
  system.advance(by: 5)
  boot.advance(by: .seconds(1))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().filter { $0.kind == .driftDetected }.map(\.seconds) == [7])
}

/// A bucket within a millisecond of the limit is not stored at it, though a write rounds the bucket up to the
/// millisecond: a creep of 4.9996 s, under the 5 s limit, is stored as 4999 ms, and a restart at once, with nothing
/// more adopted, starts `ok`.
@Test(.timeLimit(.minutes(1))) func aBucketJustUnderTheLimitIsNotStoredAtIt() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    node.step(seconds: 4.9996)
    #expect(node.state == .ok)
    #expect(try node.storedBucketMilliseconds() == 4_999)
  }
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().allSatisfy { $0.kind != .driftDetected })
  #expect(try node.storedBucketMilliseconds() == 4_999)
}

/// A bucket stored at the limit, as a release before stored the level that caught a creep and as a write from the
/// clocks read when the node fell behind can, is not caught at the next start on its own: the start keeps it just
/// under the limit, and with nothing adopted starts `ok`.
@Test(.timeLimit(.minutes(1))) func aBucketStoredAtTheLimitIsNotCaughtAtTheNextStartOnItsOwn() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    _ = try node.clockGuard.flush()
    try node.database.withConnection { try $0.run("UPDATE clock_mark SET drift_ms = 5000 WHERE slot = 1") }
  }
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().allSatisfy { $0.kind != .driftDetected })
  #expect(try node.storedBucketMilliseconds() == 4_999)
}

/// The bucket is under the limit after every reading, whatever the clock does: what fills it to the limit is caught,
/// not adopted, and so not kept. Creeps, a creep caught and turned back, steps undone in part and in full, creep
/// while a step settles, and a restart within the boot, at the defaults and at the least limit.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [ClockGuardSettings.defaults, clockSettings(limit: 1, settle: 120, spread: 250)])
func theBucketIsUnderTheLimitAfterEveryReading(settings: ClockGuardSettings) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  let limit = TimeInterval(settings.backwardsLimitSeconds)
  let moves: [TimeInterval] = [
    0.6, 0.6, -1.2, 0.9, 0.3, 2, -1.7, 0.9, 0.9, 0.9, -2.5, 2, -1.2, 2, -2, 0.5, 0.95, -0.4, 2, 0.45, 0.45,
    0.45,
  ].map { $0 * limit }
  for restart in [false, true] {
    let node = try GuardedNode(in: directory, system: system, boot: boot, settings: settings)
    for move in moves {
      node.step(seconds: move)
      #expect(
        try node.storedBucketMilliseconds() < settings.backwardsLimitSeconds * 1000, "\(restart) \(move)")
      node.pass(1)
      #expect(
        try node.storedBucketMilliseconds() < settings.backwardsLimitSeconds * 1000, "\(restart) \(move)")
    }
    system.advance(by: 10 + 0.9 * limit)
    boot.advance(by: .seconds(10))
  }
}

/// Steps of exactly the limit, back to back, are caught at the first: 720 of them, an hour, never move the mark.
@Test(.timeLimit(.minutes(1))) func backToBackStepsOfTheLimitNeverMoveTheMark() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(100)
  for _ in 0..<720 {
    node.step(5)
    #expect(node.state == .unconfirmed)
  }
  #expect(node.now == Fleet.start + 100)
  node.pass(120)
  #expect(node.state == .ok)
  #expect(node.now == Fleet.start + 3820)
}

/// A time service slewing the clock at the drain rate, the kernel's limit on an NTP frequency correction, for a
/// whole day, never trips the bucket.
@Test(.timeLimit(.minutes(1))) func aClockSlewedAtTheDrainRateForADayIsNeverCaught() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  var caught = false
  for _ in 0..<8640 where !caught {
    node.slew(10, ppm: 500)
    caught = node.state != .ok
  }
  #expect(!caught)
  #expect(node.now == Fleet.start + 86_443)
}

/// A clock running faster than the drain rate is caught once its lead over the monotonic clock, less what drained,
/// reaches the limit: at 600 ppm against 500, after about 50 000 s.
@Test(.timeLimit(.minutes(1))) func aClockRunningFasterThanTheDrainRateIsCaught() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  var caughtAfter: Int64?
  for reading in 1...8640 as ClosedRange<Int64> where caughtAfter == nil {
    node.slew(10, ppm: 600)
    if node.state == .unconfirmed { caughtAfter = reading * 10 }
  }
  let after = try #require(caughtAfter)
  #expect((49_000...51_000).contains(after))
}

/// Within one boot, the bucket outlives a restart, drained only by the time the boot clock says passed.
@Test(.timeLimit(.minutes(1))) func theDriftBucketOutlivesARestartWithinOneBoot() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(64)
    node.step(seconds: 4.9)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 10)
  boot.advance(by: .seconds(10))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .ok)
  node.pass(54)
  node.step(seconds: 4.9)
  #expect(node.state == .unconfirmed)
}

/// After a reboot nothing says how long the node was stopped, so the bucket is kept as it was, undrained, and the
/// time the start adopts counts into it.
@Test(.timeLimit(.minutes(1))) func afterARebootTheDriftBucketIsKeptUndrained() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(64)
    node.step(seconds: 4.9)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 1)
  boot.reboot()
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 68)
  #expect(try node.clockGuard.flush().map(\.kind) == [.started, .driftDetected])
}

// MARK: - Persistence

@Test(.timeLimit(.minutes(1))) func theMarkSurvivesAStopAndAStart() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  do {
    let node = try GuardedNode(in: directory, system: system)
    node.pass(1000)
    #expect(node.now == Fleet.start + 1000)
    _ = try node.clockGuard.flush()
  }
  #expect(
    try GuardedNode(in: directory, system: system).storedMark()
      == StoredMarkRow(highWater: Fleet.start + 1000, quarantined: false))
  system.advance(by: -900)
  let node = try GuardedNode(in: directory, system: system)
  #expect(node.state == .behind)
  #expect(node.now == Fleet.start + 1000)
}

/// A crash loses at most the mark's write interval of it, and the restarted node still holds what was written.
@Test(.timeLimit(.minutes(1))) func aCrashLosesNoMoreOfTheMarkThanItsWriteInterval() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  do {
    let node = try GuardedNode(in: directory, system: system)
    _ = try node.clockGuard.checkpoint()
    node.pass(20)
    _ = try node.clockGuard.checkpoint()
    node.pass(14)
    _ = try node.clockGuard.checkpoint()
    #expect(node.now == Fleet.start + 34)
  }
  system.advance(by: -24)
  let node = try GuardedNode(in: directory, system: system)
  #expect(try node.storedMark()?.highWater == Fleet.start + 20)
  #expect(
    node.clockGuard.status == ClockStatus(state: .behind, highWater: Fleet.start + 20, behindSeconds: 10))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [ClockGuard.coordinatorMarkWriteInterval, ClockGuard.workerMarkWriteInterval])
func theMarkIsWrittenAtMostOncePerIntervalButAtEveryStateChangeAndAtShutdown(interval: Duration) throws {
  let seconds = interval.components.seconds
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start), markWriteInterval: interval)
  // Seeded by the migration, from the replay store's migration just before it.
  #expect(try node.storedMark() == StoredMarkRow(highWater: Fleet.start, quarantined: false))
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started])
  #expect(try node.storedMark()?.highWater == Fleet.start)
  node.pass(seconds - 1)
  #expect(try node.clockGuard.checkpoint().isEmpty)
  #expect(try node.storedMark()?.highWater == Fleet.start)
  node.pass(1)
  #expect(try node.clockGuard.checkpoint().isEmpty)
  #expect(try node.storedMark()?.highWater == Fleet.start + seconds)
  node.pass(1)
  #expect(try node.clockGuard.flush().isEmpty)
  #expect(try node.storedMark()?.highWater == Fleet.start + seconds + 1)
  node.pass(1)
  node.step(-3)
  let changed = try node.clockGuard.checkpoint()
  #expect(changed.map(\.kind) == [.stateChanged])
  #expect(changed.first?.from == .ok)
  #expect(changed.first?.to == .holding)
  #expect(try node.storedMark()?.highWater == Fleet.start + seconds + 2)
}

@Test(.timeLimit(.minutes(1))) func everyStateChangeIsRecordedInTheEventLog() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(100)
  for move: Int64 in [-3, -10, 9, 4] {
    node.step(move)
    _ = try node.clockGuard.checkpoint()
  }
  #expect(
    try node.events() == [
      "started ok", "state_changed ok holding", "state_changed holding behind",
      "state_changed behind holding",
      "state_changed holding ok",
    ])
}

// MARK: - Refusals

/// The guard counts, in guarded time, how long each refusal of new work lasted once it ends, and says since when the
/// node has taken work: from the guard's making, or the latest refusal's end. A forward step's span covers the step.
@Test(.timeLimit(.minutes(1))) func theGuardCountsTheGuardedTimeEachRefusalLasted() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  #expect(node.clockGuard.refusals == ClockRefusals(refusedSeconds: 0, takingWorkSince: Fleet.start))
  node.pass(10)
  node.step(600)
  #expect(node.clockGuard.refusals == ClockRefusals(refusedSeconds: 0, takingWorkSince: nil))
  node.pass(120)
  #expect(node.state == .ok)
  #expect(node.clockGuard.refusals == ClockRefusals(refusedSeconds: 720, takingWorkSince: Fleet.start + 730))
  // Behind: guarded time stands at the mark while the system clock catches up, then goes on past it.
  node.step(-60)
  #expect(node.clockGuard.refusals == ClockRefusals(refusedSeconds: 720, takingWorkSince: nil))
  node.pass(70)
  #expect(node.state == .ok)
  #expect(node.clockGuard.refusals == ClockRefusals(refusedSeconds: 730, takingWorkSince: Fleet.start + 740))
}

/// A node that starts refusing work, unable to tell time that passed from a step, counts from its stored mark.
@Test(.timeLimit(.minutes(1))) func aStartThatRefusesWorkCountsItsRefusalFromTheMark() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 600)
  boot.reboot()
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.clockGuard.refusals == ClockRefusals(refusedSeconds: 0, takingWorkSince: nil))
  node.pass(120)
  #expect(node.clockGuard.refusals == ClockRefusals(refusedSeconds: 720, takingWorkSince: Fleet.start + 720))
}

/// A refusal through a reset and its quarantine ends with guarded time below where it began: it counts nothing.
@Test(.timeLimit(.minutes(1))) func aRefusalEndingBelowWhereItBeganCountsNothing() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  try corrected.apply(try corrected.reset())
  #expect(corrected.node.clockGuard.refusals == ClockRefusals(refusedSeconds: 0, takingWorkSince: nil))
  try corrected.node.clockGuard.completeQuarantine()
  #expect(
    corrected.node.clockGuard.refusals == ClockRefusals(refusedSeconds: 0, takingWorkSince: corrected.raw))
}

// MARK: - Concurrency

@Test(.timeLimit(.minutes(1))) func guardedTimeNeverGoesBackUnderConcurrentReads() async throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  let clock = node.clockGuard.clock
  let system = node.system
  let monotonic = node.monotonic
  let monotonicReads = await withTaskGroup(of: Bool.self) { group in
    // The system clock jitters back, within the limit and beyond it, and forward again while time passes.
    group.addTask {
      for round in 0..<2_000 {
        system.advance(by: round.isMultiple(of: 2) ? -7.25 : 7.5)
        monotonic.advance(by: .milliseconds(250))
      }
      return true
    }
    for _ in 0..<8 {
      group.addTask {
        var last = Date.distantPast
        for _ in 0..<2_000 {
          let now = clock.now()
          guard now >= last else { return false }
          last = now
        }
        return true
      }
    }
    var all: [Bool] = []
    for await result in group { all.append(result) }
    return all
  }
  #expect(monotonicReads == Array(repeating: true, count: 9))
}

// MARK: - Reset and quarantine

/// A node that was ahead by an hour and was corrected: its system clock is an hour behind its mark.
struct CorrectedNode {
  let fleet: Fleet
  let node: GuardedNode
  /// The mark it holds and the system clock now, in whole seconds.
  let mark: Int64
  let raw: Int64

  init(
    in directory: TemporaryDirectory, boot: ManualBootClock = ManualBootClock(),
    kind: DatabaseKind = clockNodeKind
  ) throws {
    fleet = try Fleet()
    node = try GuardedNode(in: directory, system: fleet.clock, boot: boot, kind: kind)
    node.pass(100)
    node.step(-3600)
    mark = Fleet.start + 100
    raw = Fleet.start + 100 - 3600
  }

  /// A reset of `node`'s `replaces`, as the authority signs it at `issuedAt`, verified against the roster.
  func reset(
    for node: String = Fleet.mac, replaces: Int64? = nil, issuedAt: Int64? = nil, lifetime: Int64 = 300
  ) throws -> ClockReset {
    let encoded = try fleet.clockReset(
      for: node, replaces: replaces ?? mark, issuedAt: issuedAt ?? raw, lifetime: lifetime)
    let verifier = ClockResetVerifier(
      fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: fleet.clock)
    return ClockReset(try verifier.verify(encoded, current: fleet.roster, highestEpochSeen: 1))
  }

  func apply(_ reset: ClockReset) throws(ClockResetRefusal) {
    try node.clockGuard.applyReset(reset, nodeID: Fleet.mac, agreementLimit: .seconds(5))
  }
}

@Test(.timeLimit(.minutes(1))) func aResetIsAppliedOnlyToABehindNodeItNamesWithItsMarkAndAnAgreeingClock()
  throws
{
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  #expect(corrected.node.state == .behind)
  let refusals: [(ClockReset, ClockResetRefusal)] = [
    (try corrected.reset(for: Fleet.otherMac), .otherNode),
    (try corrected.reset(replaces: corrected.mark - 1), .markMismatch),
    (try corrected.reset(replaces: corrected.mark + 1), .markMismatch),
    (try corrected.reset(issuedAt: corrected.raw + 6), .clockDisagrees),
    (try corrected.reset(issuedAt: corrected.raw - 301), .expired),
    (try corrected.reset(issuedAt: corrected.raw - 11, lifetime: 10), .expired),
  ]
  for (reset, refusal) in refusals {
    #expect(throws: refusal) { try corrected.apply(reset) }
  }
  #expect(corrected.node.state == .behind)
  #expect(corrected.node.now == corrected.mark)

  // Not behind: a node within the limit of its mark, and one with no excursion at all.
  corrected.node.pass(3600 - 4)
  #expect(corrected.node.state == .holding)
  #expect(throws: ClockResetRefusal.notBehind) {
    try corrected.apply(try corrected.reset(issuedAt: corrected.raw + 3596))
  }
  corrected.node.pass(4)
  #expect(corrected.node.state == .ok)
  #expect(throws: ClockResetRefusal.notBehind) {
    try corrected.apply(try corrected.reset(issuedAt: corrected.raw + 3600))
  }
  _ = try corrected.node.clockGuard.flush()
  #expect(try !corrected.node.events().contains { $0.hasPrefix("reset_applied") })
  #expect(try corrected.node.storedMark() == StoredMarkRow(highWater: corrected.mark, quarantined: false))
}

/// A quarantined node still says how far behind its mark its clock is, and refuses another reset until the
/// quarantine is complete, saying so.
@Test(.timeLimit(.minutes(1))) func aQuarantinedNodeReportsHowFarBehindItIsAndRefusesAnotherReset() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  try corrected.apply(try corrected.reset())
  corrected.node.pass(100)
  corrected.node.step(-3600)
  #expect(
    corrected.node.clockGuard.status
      == ClockStatus(state: .quarantined, highWater: corrected.raw + 100, behindSeconds: 3600))
  let again = try corrected.reset(replaces: corrected.raw + 100, issuedAt: corrected.raw - 3500)
  #expect(throws: ClockResetRefusal.quarantinePending) { try corrected.apply(again) }
  try corrected.node.clockGuard.completeQuarantine()
  #expect(corrected.node.state == .behind)
  try corrected.apply(again)
  #expect(corrected.node.state == .quarantined)
}

/// However wide the agreement limit a caller asks for, a reset may be issued no further ahead of the node's clock
/// than the backwards limit.
@Test(.timeLimit(.minutes(1))) func theAgreementLimitIsNeverWiderThanTheBackwardsLimit() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  #expect(throws: ClockResetRefusal.clockDisagrees) {
    try corrected.node.clockGuard.applyReset(
      try corrected.reset(issuedAt: corrected.raw + 6), nodeID: Fleet.mac, agreementLimit: .seconds(60))
  }
  #expect(throws: ClockResetRefusal.clockDisagrees) {
    try corrected.node.clockGuard.applyReset(
      try corrected.reset(issuedAt: corrected.raw + 2), nodeID: Fleet.mac, agreementLimit: .seconds(1))
  }
  try corrected.node.clockGuard.applyReset(
    try corrected.reset(issuedAt: corrected.raw + 5), nodeID: Fleet.mac, agreementLimit: .seconds(60))
  #expect(corrected.node.state == .quarantined)
}

/// A reset reaches a node some time after it is signed: one issued up to its whole lifetime ago is applied, the
/// lifetime and the mark it names bounding how late.
@Test(.timeLimit(.minutes(1))) func aResetSignedEarlierInItsLifetimeIsApplied() throws {
  for age: Int64 in [6, 299, 300] {
    let directory = try TemporaryDirectory()
    let corrected = try CorrectedNode(in: directory)
    try corrected.apply(try corrected.reset(issuedAt: corrected.raw - age))
    #expect(corrected.node.state == .quarantined)
  }
}

/// Applying a reset returns what it wrote, for the node to log and alert on, and so does completing a quarantine.
@Test(.timeLimit(.minutes(1))) func applyingAResetReturnsTheEventsItWrote() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  let applied = try corrected.node.clockGuard.applyReset(
    try corrected.reset(), nodeID: Fleet.mac, agreementLimit: .seconds(5))
  // Those the guard held unwritten come first: its start and its change to behind.
  #expect(applied.map(\.kind) == [.started, .stateChanged, .resetApplied])
  #expect(applied.last?.replacedHighWater == corrected.mark)
  #expect(applied.last?.highWater == corrected.raw)
  let completed = try corrected.node.clockGuard.completeQuarantine()
  #expect(completed.map(\.kind) == [.quarantineCompleted])
  #expect(try corrected.node.clockGuard.completeQuarantine().isEmpty)
}

/// A reset lowers the mark to the system clock and puts the node in quarantine, which outlives a restart and ends
/// only when the node says its quarantine is complete.
@Test(.timeLimit(.minutes(1)))
func anAppliedResetLowersTheMarkAndQuarantinesTheNodeUntilItsQuarantineIsComplete() throws {
  let directory = try TemporaryDirectory()
  let system: ManualClock
  let raw: Int64
  do {
    let corrected = try CorrectedNode(in: directory)
    let reset = try corrected.reset(issuedAt: corrected.raw - 5)
    try corrected.apply(reset)
    let node = corrected.node
    #expect(
      node.clockGuard.status == ClockStatus(state: .quarantined, highWater: corrected.raw, behindSeconds: 0))
    #expect(node.state.refusesWork)
    #expect(node.now == corrected.raw)
    #expect(try node.storedMark() == StoredMarkRow(highWater: corrected.raw, quarantined: true))
    let recorded = try node.database.withConnection { connection in
      try connection.row(
        "SELECT replaced_high_water, high_water, reset_object, reset_hash FROM clock_events WHERE event = 'reset_applied'"
      ) { row in
        (try row.integer(0), try row.integer(1), try row.blob(2), try row.blob(3))
      }
    }
    #expect(recorded?.0 == corrected.mark)
    #expect(recorded?.1 == corrected.raw)
    #expect(recorded?.2 == reset.object.encoded)
    #expect(recorded?.3 == reset.object.contentHash)
    node.pass(10)
    #expect(node.now == corrected.raw + 10)
    #expect(node.state == .quarantined)
    _ = try node.clockGuard.flush()
    system = node.system
    raw = corrected.raw
  }
  let restarted = try GuardedNode(in: directory, system: system)
  #expect(restarted.state == .quarantined)
  try restarted.clockGuard.completeQuarantine()
  #expect(restarted.state == .ok)
  #expect(try restarted.storedMark() == StoredMarkRow(highWater: raw + 10, quarantined: false))
  #expect(
    try restarted.events() == [
      "started ok", "state_changed ok behind", "reset_applied behind quarantined", "started quarantined",
      "quarantine_completed quarantined ok",
    ])
  // Completing it again changes nothing, so a quarantine interrupted part-way can simply be run again.
  try restarted.clockGuard.completeQuarantine()
  #expect(try restarted.events().count == 5)
}

/// The guard says which reset it applied last, by content hash, for the node's heartbeats to report; a restart
/// reads it from the event log. None before any is applied.
@Test(.timeLimit(.minutes(1))) func theGuardNamesTheLatestResetItApplied() throws {
  let directory = try TemporaryDirectory()
  let system: ManualClock
  let second: ClockReset
  do {
    let corrected = try CorrectedNode(in: directory)
    #expect(corrected.node.clockGuard.appliedReset == nil)
    let first = try corrected.reset()
    try corrected.apply(first)
    #expect(corrected.node.clockGuard.appliedReset == first.object.contentHash)
    try corrected.node.clockGuard.completeQuarantine()
    corrected.node.pass(100)
    corrected.node.step(-3600)
    second = try corrected.reset(replaces: corrected.raw + 100, issuedAt: corrected.raw - 3500)
    try corrected.apply(second)
    #expect(corrected.node.clockGuard.appliedReset == second.object.contentHash)
    system = corrected.node.system
  }
  let restarted = try GuardedNode(in: directory, system: system)
  #expect(restarted.clockGuard.appliedReset == second.object.contentHash)
}

/// The guard says how far the latest reset lowered its mark, for the coordinator's quarantine to move back what it
/// stamped ahead, and when it was applied, before which the coordinator takes no claim or heartbeat
/// (docs/spec/time.md, "Quarantine"), after a restart too.
@Test(.timeLimit(.minutes(1))) func theGuardSaysHowFarTheLatestResetLoweredTheMark() throws {
  let directory = try TemporaryDirectory()
  let system: ManualClock
  let reset: ClockReset
  do {
    let corrected = try CorrectedNode(in: directory)
    #expect(corrected.node.clockGuard.latestReset == nil)
    reset = try corrected.reset()
    try corrected.apply(reset)
    let latest = LatestReset(
      hash: reset.object.contentHash, lowered: corrected.mark - corrected.raw, appliedAt: corrected.raw)
    #expect(corrected.node.clockGuard.latestReset == latest)
    system = corrected.node.system
  }
  system.advance(by: 600)
  let restarted = try GuardedNode(in: directory, system: system)
  #expect(restarted.clockGuard.latestReset?.lowered == 3_600)
  #expect(restarted.clockGuard.latestReset?.hash == reset.object.contentHash)
  #expect(restarted.clockGuard.latestReset?.appliedAt == Fleet.start + 100 - 3_600)
}

/// A reset names the mark it replaces, which it changes: it works once.
@Test(.timeLimit(.minutes(1))) func aResetIsAppliedOnce() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  let reset = try corrected.reset()
  try corrected.apply(reset)
  try corrected.node.clockGuard.completeQuarantine()
  corrected.node.step(-3600)
  #expect(corrected.node.state == .behind)
  #expect(throws: ClockResetRefusal.markMismatch) { try corrected.apply(reset) }
}

/// A reset is refused once applied, even when the node is back where it was: behind the same mark, with a clock
/// that agrees with it again. Nothing is recorded or changed.
@Test(.timeLimit(.minutes(1))) func aResetIsNeverAppliedTwice() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  let reset = try corrected.reset()
  try corrected.apply(reset)
  try corrected.node.clockGuard.completeQuarantine()
  // The clock runs ahead again, settles, and the mark is back to the one the reset replaced.
  corrected.node.step(3480)
  corrected.node.pass(120)
  #expect(corrected.node.now == corrected.mark)
  corrected.node.step(-3600)
  #expect(corrected.node.state == .behind)
  #expect(throws: ClockResetRefusal.alreadyApplied) { try corrected.apply(reset) }
  #expect(corrected.node.state == .behind)
  _ = try corrected.node.clockGuard.flush()
  #expect(try corrected.node.events().filter { $0.hasPrefix("reset_applied") }.count == 1)
  #expect(try corrected.node.storedMark() == StoredMarkRow(highWater: corrected.mark, quarantined: false))
}

// MARK: - Settings

@Test(.timeLimit(.minutes(1))) func clockSettingsOutsideTheirRangesAreRefusedBeforeTheGuardStarts() throws {
  #expect(ClockGuardSettings.defaults == clockSettings(limit: 5, settle: 120, drain: 500, spread: 10))
  for (limit, settle, drain, spread) in [(1, 30, 100, 1), (60, 3600, 1000, 250)]
    as [(Int64, Int64, Int64, Int64)]
  {
    try clockSettings(limit: limit, settle: settle, drain: drain, spread: spread).validate()
  }
  let refused: [(Int64, Int64, Int64, Int64, ClockGuardSettings.OutOfRange)] = [
    (0, 120, 500, 10, .init(name: "clock_backwards_limit_seconds", value: 0, range: 1...60)),
    (61, 120, 500, 10, .init(name: "clock_backwards_limit_seconds", value: 61, range: 1...60)),
    (5, 29, 500, 10, .init(name: "clock_step_settle_seconds", value: 29, range: 30...3600)),
    (5, 3601, 500, 10, .init(name: "clock_step_settle_seconds", value: 3601, range: 30...3600)),
    (5, 120, 99, 10, .init(name: "clock_drift_drain_ppm", value: 99, range: 100...1000)),
    (5, 120, 1001, 10, .init(name: "clock_drift_drain_ppm", value: 1001, range: 100...1000)),
    (5, 120, 500, 0, .init(name: "clock_read_spread_milliseconds", value: 0, range: 1...250)),
    (5, 120, 500, 251, .init(name: "clock_read_spread_milliseconds", value: 251, range: 1...250)),
  ]
  let directory = try TemporaryDirectory()
  for (limit, settle, drain, spread, refusal) in refused {
    let settings = clockSettings(limit: limit, settle: settle, drain: drain, spread: spread)
    #expect(throws: refusal) { try settings.validate() }
    #expect(throws: refusal) {
      try GuardedNode(in: directory, system: ManualClock(Fleet.start), settings: settings)
    }
  }
}

/// The spread limit's range keeps it at most a quarter of the least backwards limit: a sample within it is off by at
/// most half of it, so two such samples can never show a step between them.
@Test(.timeLimit(.minutes(1))) func theSpreadLimitCanNeverLetTwoSamplesShowAStep() throws {
  let spread = try #require(ClockGuardSettings.settings.first { $0.name == "clock_read_spread_milliseconds" })
  #expect(spread.range.upperBound * 4 <= ClockGuardSettings.backwardsLimitRange.lowerBound * 1_000)
}

func clockSettings(limit: Int64, settle: Int64, drain: Int64 = 500, spread: Int64 = 10) -> ClockGuardSettings
{
  var settings = ClockGuardSettings()
  settings.backwardsLimitSeconds = limit
  settings.stepSettleSeconds = settle
  settings.driftDrainPPM = drain
  settings.readSpreadMilliseconds = spread
  return settings
}

// MARK: - The machine's clocks

/// The guard a node makes reads the machine's own clocks: the system clock, and the continuous clock for steps.
@Test(.timeLimit(.minutes(1))) func aGuardOnTheMachinesClocksReadsTheSystemClock() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: wholeSeconds(Date()))
  // The mark is seeded as the database opens, so a stalled runner can leave it further behind than the default
  // limit before the guard is made, which then starts unconfirmed. This test is of the reading, not the limit.
  var settings = ClockGuardSettings()
  settings.backwardsLimitSeconds = ClockGuardSettings.backwardsLimitRange.upperBound
  let clockGuard = try ClockGuard(
    store: ClockMarkStore(database: database), system: SystemWallClock(), monotonic: ContinuousClock(),
    settings: settings, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  let before = Date()
  let guarded = clockGuard.clock.now()
  let after = Date()
  // The guard keeps seconds since 1970, a Double, so a read can round a fraction of a microsecond below `before`.
  #expect(guarded.timeIntervalSince(before) > -0.001)
  #expect(after.timeIntervalSince(guarded) > -0.001)
  #expect(clockGuard.status.state == .ok)
}

/// The machine says which boot it is in and how long since, so a restart within the boot can be told from a reboot.
@Test(.timeLimit(.minutes(1))) func theMachineReportsItsBootAndTimeSinceIt() throws {
  let first = try #require(SystemBootClock().now())
  let second = try #require(SystemBootClock().now())
  #expect(!first.bootID.isEmpty)
  #expect(second.bootID == first.bootID)
  #expect(first.elapsed > .zero)
  #expect(second.elapsed >= first.elapsed)
}

/// The machine's boot clock reads the boot's id once, as it is made, and never with a reading: every sample of the
/// clocks reads the boot clock, and a boot's id does not change while a process runs in it.
@Test(.timeLimit(.minutes(1))) func theMachinesBootClockReadsItsBootIDOnceNotWithEachReading() throws {
  var reads = 0
  let clock = SystemBootClock(readingBootID: {
    reads += 1
    return "boot-a"
  })
  for _ in 0..<5 { #expect(clock.now()?.bootID == "boot-a") }
  #expect(reads == 1)
}

/// A boot's id the machine did not give as the clock was made leaves it saying nothing for as long as it is used,
/// as a machine with no boot clock does: the guard then takes a start as after a reboot, and fails closed.
@Test(.timeLimit(.minutes(1))) func aBootIDThatCouldNotBeReadLeavesTheBootClockSayingNothing() throws {
  var reads = 0
  let clock = SystemBootClock(readingBootID: {
    reads += 1
    return nil
  })
  #expect(clock.now() == nil)
  #expect(clock.now() == nil)
  #expect(reads == 1)
}

/// A state refuses new work exactly when it gives a reason for it, and each reason names its state.
@Test(.timeLimit(.minutes(1))) func aStateRefusesWorkExactlyWhenItGivesAReason() {
  for state in ClockState.allCases {
    #expect((state.refusalReason != nil) == state.refusesWork, "\(state)")
  }
  #expect(
    ClockState.allCases.compactMap(\.refusalReason) == [
      "clock_behind", "clock_unconfirmed", "clock_quarantined",
    ])
}
