import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A forward step is adopted only once the system clock has held it (docs/spec/time.md, "Forward steps"): within
// the limit of where it held, both readings' uncertainty counted, beyond what the drain allows in the time, for the
// whole settle. What the clock moved while it held, and the bucket the step did not take in, stay in the bucket
// once it is adopted. These clocks creep while a step settles, on purpose.

/// The least spread and the widest: the defaults' 10 ms and a 5 s limit, and 250 ms at the least limit, 1 s.
private let settleSettings = [ClockGuardSettings.defaults, clockSettings(limit: 1, settle: 120, spread: 250)]

/// A node whose system clock the test moves, with true time kept beside it: the time that passed on every clock.
private final class TimedNode {
  let settings: ClockGuardSettings
  let node: GuardedNode
  private(set) var elapsed: TimeInterval = 0
  /// How far the test has moved the system clock beyond true time.
  private(set) var offset: TimeInterval = 0
  /// The furthest guarded time led true time at a reading while the node took work.
  private(set) var furthestWhileTakingWork = -TimeInterval.infinity

  init(_ directory: TemporaryDirectory, settings: ClockGuardSettings) throws {
    self.settings = settings
    node = try GuardedNode(in: directory, system: ManualClock(Fleet.start), settings: settings)
  }

  var limit: TimeInterval { TimeInterval(settings.backwardsLimitSeconds) }
  var drainRate: TimeInterval { TimeInterval(settings.driftDrainPPM) / 1_000_000 }

  /// The bound while no settle has been adopted: the limit, what drained since the start, and one spread.
  var creepBound: TimeInterval {
    limit + drainRate * elapsed + TimeInterval(settings.readSpreadMilliseconds) / 1000
  }

  /// How far guarded time leads true time, at a reading.
  var lead: TimeInterval { guardedSeconds(node) - elapsed }

  func step(_ seconds: TimeInterval) {
    node.step(seconds: seconds)
    offset += seconds
    note()
  }

  func pass(_ seconds: Int64, ppm: Double = 0) {
    node.slew(seconds, ppm: ppm)
    elapsed += TimeInterval(seconds)
    offset += TimeInterval(seconds) * ppm / 1_000_000
    note()
  }

  /// The events since the last call, by kind.
  func events() throws -> [ClockEvent.Kind] { try node.clockGuard.checkpoint().map(\.kind) }

  func storedBucket() throws -> TimeInterval { TimeInterval(try node.storedBucketMilliseconds()) / 1000 }

  private func note() {
    if !node.state.refusesWork { furthestWhileTakingWork = max(furthestWhileTakingWork, lead) }
  }
}

// MARK: - Creep inside a settle

/// The issue's first case: cycles of two creeping steps and an undo of one, each under the limit, with a second
/// passing. Each settle the cycles begin is started again once the clock has moved the limit from where it held,
/// so none is adopted: the node never takes work past the bucket's bound, and guarded time stays on true time.
/// Every 3 s cycle once walked guarded time 363 s ahead in 200 cycles.
@Test(.timeLimit(.minutes(1)), arguments: settleSettings)
func cyclesOfCreepInsideASettleAreNeverAdopted(settings: ClockGuardSettings) throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: settings)
  node.pass(10)
  var restarts = 0
  for _ in 0..<200 {
    node.step(0.6 * node.limit)
    node.step(0.6 * node.limit)
    node.step(-0.6 * node.limit)
    node.pass(1)
    restarts += try node.events().filter { $0 == .driftDetected }.count
  }
  #expect(node.node.state == .unconfirmed)
  #expect(node.furthestWhileTakingWork < node.creepBound)
  #expect(abs(node.lead) < 0.001)
  #expect(restarts >= 99)
}

/// The issue's second case: a step of twice the limit, then creep of 0.98 of the limit every second for 121 s. The
/// creep starts the settle again each time it has moved the limit, so nothing is adopted while it goes on; once it
/// stops, the clock is adopted a whole settle after the last start, and what it moved since then is in the bucket.
@Test(.timeLimit(.minutes(1)), arguments: settleSettings)
func aStepThatCreepsWhileItSettlesIsAdoptedOnlyOnceItHolds(settings: ClockGuardSettings) throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: settings)
  node.pass(10)
  node.step(2 * node.limit)
  let stepAt = node.elapsed
  _ = try node.events()
  var lastStart = (at: node.elapsed, offset: node.offset)
  for _ in 0..<121 {
    node.step(0.98 * node.limit)
    if try !node.events().isEmpty { lastStart = (node.elapsed, node.offset) }
    node.pass(1)
  }
  #expect(node.node.state == .unconfirmed)
  #expect(node.furthestWhileTakingWork < node.creepBound)
  #expect(abs(node.lead) < 0.001)
  let settle = TimeInterval(settings.stepSettleSeconds)
  while node.node.state == .unconfirmed, node.elapsed < lastStart.at + 2 * settle { node.pass(1) }
  #expect(node.elapsed == lastStart.at + settle)
  #expect(abs(node.lead - node.offset) < 0.001)
  let moved = node.offset - lastStart.offset
  let kept = moved - node.drainRate * (node.elapsed - stepAt)
  #expect(abs(try node.storedBucket() - kept) <= 0.001)
}

/// The issue's third case: creep of 0.45 of the limit every second. Once the bucket catches it, the settle starts
/// again at every limit the clock moves, so the creep is never adopted: guarded time leads by less than the bucket's
/// bound, and stays on true time once caught.
@Test(.timeLimit(.minutes(1)), arguments: settleSettings)
func continuousCreepIsCaughtAndNeverAdopted(settings: ClockGuardSettings) throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: settings)
  node.pass(10)
  for _ in 0..<600 {
    node.step(0.45 * node.limit)
    node.pass(1)
  }
  #expect(node.node.state == .unconfirmed)
  #expect(node.furthestWhileTakingWork < node.creepBound)
  #expect(node.lead < 0.01)
}

// MARK: - What holds

/// A step that holds still settles once, in exactly the settle time, logging the step and nothing more.
@Test(.timeLimit(.minutes(1)), arguments: [120, 600] as [Int64])
func aStepThatHoldsStillSettlesOnceInTheSettleTime(settle: Int64) throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: clockSettings(limit: 5, settle: settle))
  node.pass(10)
  node.step(10)
  node.pass(settle - 1)
  #expect(node.node.state == .unconfirmed)
  node.pass(1)
  #expect(node.node.state == .ok)
  #expect(abs(node.lead - 10) < 0.001)
  #expect(try node.events() == [.started, .steppedForward, .stateChanged, .stepAdopted, .stateChanged])
}

/// Darwin's kernel slews an `adjtime` correction at 5 000 ppm. A step settling meanwhile is not started again, at the
/// defaults or at the least limit: 0.6 s over the 120 s settle, less what drained, is under even 1 s.
@Test(.timeLimit(.minutes(1)), arguments: settleSettings + [clockSettings(limit: 1, settle: 120, spread: 1)])
func aStepSettlesWhileTheClockIsSlewedAt5000PPM(settings: ClockGuardSettings) throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: settings)
  node.pass(10)
  node.step(10)
  for _ in 1..<settings.stepSettleSeconds { node.pass(1, ppm: 5000) }
  #expect(node.node.state == .unconfirmed)
  node.pass(1, ppm: 5000)
  #expect(node.node.state == .ok)
  #expect(try node.events() == [.started, .steppedForward, .stateChanged, .stepAdopted, .stateChanged])
}

/// A 7 s `adjtime` correction slewed at 5 000 ppm fills the bucket after about 1 100 s, and the slew goes on while
/// it settles: it settles once, in the settle time, and the rest of the correction drains away.
@Test(.timeLimit(.minutes(1))) func aSlewedCorrectionTheBucketCatchesSettlesOnce() throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: .defaults)
  var remaining: TimeInterval = 7
  var caughtAt: TimeInterval?
  var adoptedAt: TimeInterval?
  var events: [ClockEvent.Kind] = []
  while remaining > 0 || node.node.state != .ok {
    let gain = min(remaining, 10 * 0.005)
    node.pass(10, ppm: gain / 10 * 1_000_000)
    remaining -= gain
    if caughtAt == nil, node.node.state == .unconfirmed { caughtAt = node.elapsed }
    if caughtAt != nil, adoptedAt == nil, node.node.state == .ok { adoptedAt = node.elapsed }
    events += try node.events()
  }
  let caught = try #require(caughtAt)
  #expect(try #require(adoptedAt) == caught + 120)
  #expect(events.filter { $0 == .driftDetected }.count == 1)
  #expect(!events.contains(.steppedForward))
}

/// The settle allows what the drain allows: a time service slewing the clock at the drain rate through a long
/// settle, 1.8 s over an hour at 500 ppm, past the least limit, does not start it again.
@Test(.timeLimit(.minutes(1))) func aSlewAtTheDrainRateNeverStartsALongSettleAgain() throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: clockSettings(limit: 1, settle: 3600))
  node.pass(10)
  node.step(2)
  for _ in 1..<360 { node.pass(10, ppm: 500) }
  #expect(node.node.state == .unconfirmed)
  node.pass(10, ppm: 500)
  #expect(node.node.state == .ok)
  #expect(try node.events() == [.started, .steppedForward, .stateChanged, .stepAdopted, .stateChanged])
}

// MARK: - Which way it moved

/// A clock that goes back the limit or more from where it held, still the limit ahead of the old timeline, starts the
/// settle again, silently; it is adopted a whole settle later. Less than the limit back does not.
@Test(.timeLimit(.minutes(1))) func aClockMovingBackTheLimitFromWhereItHeldSettlesAgain() throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: .defaults)
  node.pass(10)
  node.step(20)
  node.pass(30)
  node.step(-2)
  node.step(-2)
  node.pass(30)
  node.step(-2)
  let restartedAt = node.elapsed
  node.pass(119)
  #expect(node.node.state == .unconfirmed)
  node.pass(1)
  #expect(node.node.state == .ok)
  #expect(node.elapsed == restartedAt + 120)
  #expect(abs(node.lead - 14) < 0.001)
  #expect(try node.events() == [.started, .steppedForward, .stateChanged, .stepAdopted, .stateChanged])
}

/// A step back of the limit while a step settles starts the settle's time again, silently, but not where the clock
/// held: creep within the drain's allowance that the step back left standing still counts from where, and since
/// when, it held. After cycles of a long hold, that creep, and a step back, the step is adopted with all the creep
/// since it held in the bucket, drained over the whole settle, and guarded time never leads past the bound once the
/// bucket is filled. A step back once moved where the clock held to where it landed, so each cycle spent the
/// allowance twice: on a 3600 s settle, and at the default settle while a worker is unsure of its measure, guarded
/// time led 1.7 s further past the bound each cycle.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(3600, nil), (120, .unsure)] as [(Int64, ClockAgreement?)])
func aStepBackWhileSettlingNeverMovesWhereItHeldForward(settle: Int64, measure: ClockAgreement?) throws {
  let directory = try TemporaryDirectory()
  let settings = clockSettings(limit: 5, settle: settle, spread: 10)
  let node = try TimedNode(directory, settings: settings)
  var bound = LeadBound(settings)
  func act(_ action: (TimedNode) -> Void) throws -> [ClockEvent.Kind] {
    let wasSettling = node.node.state == .unconfirmed
    action(node)
    return try bound.note(node, wasSettling: wasSettling)
  }
  /// Holds for `seconds`, read each minute, then creeps to 10 ms inside what the drain allows over the hold, in two
  /// readings.
  func holdAndCreep(_ seconds: Int64) throws -> [ClockEvent.Kind] {
    for passed in stride(from: 0, to: seconds, by: 60) { _ = try act { $0.pass(min(60, seconds - passed)) } }
    let creep = node.limit + node.drainRate * TimeInterval(seconds) - 0.01
    return try act { $0.step(creep / 2) } + act { $0.step(creep / 2) }
  }
  _ = try act { $0.pass(10) }
  _ = try act { $0.step(100) }
  if let measure { node.node.clockGuard.observeAgreement(measure) }
  let hold = measure == nil ? settle - 10 : 3600
  for _ in 0..<3 {
    #expect(try holdAndCreep(hold).allSatisfy { $0 != .driftDetected })
    #expect(try act { $0.step(-node.limit) } == [])
    #expect(node.node.state == .unconfirmed)
  }
  if measure != nil { node.node.clockGuard.observeAgreement(.agrees) }
  _ = try holdAndCreep(settle - 10)
  for _ in 0..<(settle / 10 + 1) where node.node.state == .unconfirmed { _ = try act { $0.pass(10) } }
  #expect(node.node.state == .ok)
  let crept = node.offset - 100
  #expect(abs(try node.storedBucket() - max(0, crept - node.drainRate * (node.elapsed - 10))) <= 0.002)
  var room = node.limit - (try node.storedBucket()) - 0.02
  while room > 0 {
    let creep = min(room, 0.5)
    _ = try act { $0.step(creep) }
    room -= creep
  }
  #expect(bound.worst < 0)
}

/// The movement is judged with both readings' uncertainty: 0.8 s of creep in two readings at the least limit, each
/// alone well under it, with the reading the clock held at and the latest each off by up to 125 ms, starts the
/// settle again and is logged as creep that added up to the limit.
@Test(.timeLimit(.minutes(1))) func movementWithinTheReadingsUncertaintyOfTheLimitStartsTheSettleAgain()
  throws
{
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: clockSettings(limit: 1, settle: 120, spread: 250))
  node.pass(10)
  node.node.reads.stall([.milliseconds(250)], .afterReading)
  node.step(2)
  node.pass(10)
  node.step(0.4)
  node.node.reads.stall([.milliseconds(250)], .afterReading)
  node.step(0.4)
  let restartedAt = node.elapsed
  #expect(try node.events() == [.started, .steppedForward, .stateChanged, .driftDetected])
  node.pass(119)
  #expect(node.node.state == .unconfirmed)
  node.pass(1)
  #expect(node.elapsed == restartedAt + 120)
  #expect(node.node.state == .ok)
}

// MARK: - The bucket at adoption

/// Creep the bucket held before a step is not part of the step, so it stays in the bucket once the step is
/// adopted, drained over the settle; the next creep adds to it.
@Test(.timeLimit(.minutes(1))) func aStepKeepsTheBucketItCarriedOnceAdopted() throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: .defaults)
  node.pass(10)
  node.step(3)
  node.step(10)
  node.pass(120)
  #expect(node.node.state == .ok)
  #expect(abs(try node.storedBucket() - (3 - 0.000_5 * 120)) <= 0.001)
  node.step(2.5)
  #expect(node.node.state == .unconfirmed)
  #expect(try node.events().contains(.driftDetected))
}

/// Creep the bucket caught is part of the step it settles as, so once that is adopted the bucket holds only what
/// the clock moved since it held: none here.
@Test(.timeLimit(.minutes(1))) func aCaughtCreepAdoptedLeavesTheBucketEmpty() throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: .defaults)
  node.pass(10)
  node.step(3)
  node.step(3)
  #expect(node.node.state == .unconfirmed)
  node.pass(120)
  #expect(node.node.state == .ok)
  #expect(try node.storedBucket() == 0)
}

/// What the clock moved while it held, under the limit, goes into the bucket once adopted, drained over the whole
/// settle, from the reading that began it, as an undo is, not from where the clock last held.
@Test(.timeLimit(.minutes(1))) func whatTheClockMovedWhileItHeldIsChargedOnceAdopted() throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: .defaults)
  node.pass(10)
  node.step(10)
  node.pass(60)
  node.step(3)
  node.step(3)
  #expect(try node.events() == [.started, .steppedForward, .stateChanged, .driftDetected])
  node.pass(60)
  node.step(2)
  node.pass(60)
  #expect(node.node.state == .ok)
  #expect(abs(try node.storedBucket() - (2 - 0.000_5 * 180)) <= 0.001)
}

/// An adoption that would fill the bucket to the limit is not one: the settle starts again from where the clock is,
/// logged as creep, and the bucket the step carried drains through the next settle until the step is adopted.
@Test(.timeLimit(.minutes(1))) func anAdoptionThatWouldFillTheBucketSettlesAgain() throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: .defaults)
  node.pass(10)
  node.step(4)
  node.step(10)
  node.pass(1)
  node.step(1.5)
  _ = try node.events()
  node.pass(119)
  #expect(node.node.state == .unconfirmed)
  #expect(try node.events() == [.driftDetected])
  node.pass(120)
  #expect(node.node.state == .ok)
  #expect(abs(try node.storedBucket() - (4 - 0.000_5 * 240)) <= 0.001)
}

// MARK: - The ratchet

/// A clock running fast is adopted in held steps only while it moves less than the limit, plus what drained, over a
/// settle: with readings this exact, below `limit / settle + drain`, 42 167 ppm at the defaults. Just above, it is
/// never adopted once caught, and guarded time stays within the bucket's bound; just below, it is adopted in steps
/// that each settled.
@Test(.timeLimit(.minutes(1)), arguments: [(1.01, false), (0.98, true)] as [(Double, Bool)])
func aFastClockIsAdoptedOnlyBelowTheRateASettleAllows(ofThreshold fraction: Double, adopted: Bool) throws {
  let directory = try TemporaryDirectory()
  let settings = ClockGuardSettings.defaults
  let node = try TimedNode(directory, settings: settings)
  let threshold =
    TimeInterval(settings.backwardsLimitSeconds) / TimeInterval(settings.stepSettleSeconds)
    + TimeInterval(settings.driftDrainPPM) / 1_000_000
  var bound = LeadBound(settings)
  var caught = false
  var adoptions = 0
  for _ in 0..<3600 {
    let before = node.node.state
    node.pass(1, ppm: fraction * threshold * 1_000_000)
    try bound.note(node, wasSettling: before == .unconfirmed)
    if node.node.state == .unconfirmed { caught = true }
    if caught, before == .unconfirmed, node.node.state == .ok { adoptions += 1 }
  }
  #expect(caught)
  #expect((adoptions > 0) == adopted)
  #expect(bound.worst < 0)
  if !adopted { #expect(node.furthestWhileTakingWork < node.creepBound) }
}

/// The issue's first case slowed to a cycle a minute moves the clock less than the limit over a settle, so it is
/// adopted in held steps; guarded time never leads past the bound on the latest of them.
@Test(.timeLimit(.minutes(1)), arguments: settleSettings)
func slowCyclesOfCreepAreAdoptedOnlyInHeldSteps(settings: ClockGuardSettings) throws {
  let directory = try TemporaryDirectory()
  let node = try TimedNode(directory, settings: settings)
  var bound = LeadBound(settings)
  node.pass(10)
  for _ in 0..<200 {
    for move in [0.6, 0.6, -0.6] {
      let before = node.node.state
      node.step(move * node.limit)
      try bound.note(node, wasSettling: before == .unconfirmed)
    }
    let before = node.node.state
    node.pass(60)
    try bound.note(node, wasSettling: before == .unconfirmed)
  }
  #expect(bound.worst < 0)
}

// MARK: - Restarts and vetoes

/// A restart while caught creep settles starts the settle again from the stored mark, and it still settles once:
/// guarded time never leads past the bound.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aRestartWhileCaughtCreepSettlesStillSettlesOnce(slewing: Bool) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  let settings = ClockGuardSettings.defaults
  var bound = LeadBound(settings)
  let ppm = slewing ? 5000.0 : 0
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    node.step(3)
    node.step(3)
    #expect(node.state == .unconfirmed)
    try bound.note(try node.clockGuard.checkpoint().map(\.kind), offset: 6, wasSettling: false) {
      TimeInterval(try node.storedBucketMilliseconds()) / 1000
    }
    for _ in 0..<60 { node.slew(1, ppm: ppm) }
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 5)
  boot.advance(by: .seconds(5))
  var elapsed: TimeInterval = 75
  var offset = 6 + 60 * ppm / 1_000_000
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .unconfirmed)
  try bound.note(try node.clockGuard.checkpoint().map(\.kind), offset: offset, wasSettling: false) {
    TimeInterval(try node.storedBucketMilliseconds()) / 1000
  }
  var settled: TimeInterval?
  for _ in 0..<600 where settled == nil {
    let before = node.state
    node.slew(1, ppm: ppm)
    elapsed += 1
    offset += ppm / 1_000_000
    try bound.note(
      try node.clockGuard.checkpoint().map(\.kind), offset: offset, wasSettling: before == .unconfirmed
    ) {
      TimeInterval(try node.storedBucketMilliseconds()) / 1000
    }
    if node.state == .ok {
      settled = elapsed
      bound.check(lead: guardedSeconds(node) - elapsed, elapsed: elapsed, starts: 1)
    }
  }
  #expect(try #require(settled) <= 75 + 2 * 120)
  #expect(bound.worst < 0)
}

/// A settle started again by movement is judged afresh: the veto of the settle before it no longer stands, so the
/// next settle that ends while the measure disputes the clock is vetoed again, and logged.
@Test(.timeLimit(.minutes(1))) func movementWhileVetoedStartsTheSettleAndItsVetoAgain() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.clockGuard.observeAgreement(.agrees)
  node.pass(10)
  node.step(10)
  node.clockGuard.observeAgreement(.disputes)
  node.pass(120)
  #expect(try node.clockGuard.flush().last?.kind == .stepVetoed)
  node.step(3)
  node.step(3)
  node.pass(119)
  #expect(try node.clockGuard.flush().map(\.kind) == [.driftDetected])
  node.pass(1)
  #expect(try node.clockGuard.flush().map(\.kind) == [.stepVetoed])
  node.clockGuard.observeAgreement(.agrees)
  node.pass(120)
  #expect(node.state == .ok)
}

// MARK: - The bound

/// The bound on how far guarded time may lead true time (docs/spec/time.md, "Creeping steps"), as a test that
/// moves the clocks can know it: where the system clock was when the latest settle last began, less the bucket that
/// settle carried, plus the limit, what drained since the first start and one spread. A settle's start is logged:
/// `stepped_forward`, `start_unconfirmed`, or `drift_detected`. A settle's carried bucket is the bucket as it stood
/// after a step, and none after creep caught; a settle started again keeps it, and a restart the node logs as creep
/// is taken to carry none, which only loosens the bound.
private struct LeadBound {
  let settings: ClockGuardSettings
  private(set) var held: TimeInterval = 0
  private var carried: TimeInterval = 0
  private(set) var worst = -TimeInterval.infinity

  init(_ settings: ClockGuardSettings) { self.settings = settings }

  /// Notes the events of a reading at the system clock's `offset` from true time.
  mutating func note(
    _ events: [ClockEvent.Kind], offset: TimeInterval, wasSettling: Bool,
    bucket: () throws -> TimeInterval
  ) rethrows {
    for kind in events {
      switch kind {
      case .steppedForward, .startUnconfirmed:
        if !wasSettling { carried = try bucket() }
      case .driftDetected:
        carried = 0
      default:
        continue
      }
      held = offset - carried
    }
  }

  /// Notes the reading `node` just took, and checks it if the node takes work. Returns the reading's events.
  @discardableResult
  mutating func note(_ node: TimedNode, wasSettling: Bool) throws -> [ClockEvent.Kind] {
    let events = try node.events()
    try note(events, offset: node.offset, wasSettling: wasSettling) { try node.storedBucket() }
    if !node.node.state.refusesWork { check(lead: node.lead, elapsed: node.elapsed, starts: 0) }
    return events
  }

  /// Checks a reading at which the node takes work, `lead` ahead of true time after `elapsed` of it.
  mutating func check(lead: TimeInterval, elapsed: TimeInterval, starts: Int) {
    let bound =
      held + TimeInterval(settings.backwardsLimitSeconds)
      + TimeInterval(settings.driftDrainPPM) / 1_000_000 * elapsed
      + TimeInterval(settings.readSpreadMilliseconds) / 1000
      // The stored bucket is read rounded up to the millisecond, and a start keeps it under the limit by one.
      + 0.001 * TimeInterval(starts + 1)
    worst = max(worst, lead - bound)
  }
}

/// A seeded run of steps past the limit, partial and full undos, creeps, holds past the settle, slews at up to
/// 50 000 ppm, creep to just within what the drain allows while a step settles and a step back of the limit after
/// it, creep that fills the bucket to just under the limit, disputes and their end, restarts within the boot and
/// after a reboot, each reading's system clock off its monotonic midpoint by up to half the spread limit. Returns the
/// most guarded time led true time past the bound while the node took work, and how many settles ended with the node
/// taking work.
func leadBoundExcess(settings: ClockGuardSettings, seed: UInt64, actions: Int) throws -> (
  excess: TimeInterval, settlesEnded: Int
) {
  var random = SplitMix64(seed: seed)
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  var node: GuardedNode? = try GuardedNode(in: directory, system: system, boot: boot, settings: settings)
  var bound = LeadBound(settings)
  // How far the test has moved the system clock beyond true time.
  var offset: TimeInterval = 0
  var starts = 0
  var settlesEnded = 0
  var measure: ClockAgreement?
  // Where, and when in true time, the system clock last held: a settle's start or a move the node logged, or a
  // step back below it.
  var held: (offset: TimeInterval, at: TimeInterval) = (0, 0)
  let limit = TimeInterval(settings.backwardsLimitSeconds)
  let spread = Duration.milliseconds(settings.readSpreadMilliseconds)
  let spreadSeconds = TimeInterval(settings.readSpreadMilliseconds) / 1000
  let drainRate = TimeInterval(settings.driftDrainPPM) / 1_000_000
  let settle = TimeInterval(settings.stepSettleSeconds)
  /// True time now, past `Fleet.start`.
  func now() -> TimeInterval { system.now().timeIntervalSince1970 - offset - TimeInterval(Fleet.start) }
  func noteHeld(_ events: [ClockEvent.Kind]) {
    if events.contains(where: { [.steppedForward, .startUnconfirmed, .driftDetected].contains($0) }) {
      held = (offset, now())
    }
  }
  func read(_ node: GuardedNode, wasSettling: Bool) throws {
    var stalledAfter: TimeInterval = 0
    if random.unit() < 0.7 {
      let stall = random.unit() < 0.5 ? spread : spread * random.unit()
      if random.unit() < 0.5 {
        node.reads.stall([stall], .beforeReading)
      } else {
        node.reads.stall([stall], .afterReading)
        stalledAfter =
          TimeInterval(stall.components.seconds) + TimeInterval(stall.components.attoseconds) / 1e18
      }
    }
    let guarded = node.clockGuard.clock.now().timeIntervalSince1970
    // True time when the system clock was read, past `Fleet.start`.
    let elapsed = node.system.now().timeIntervalSince1970 - stalledAfter - offset - TimeInterval(Fleet.start)
    let events = try node.clockGuard.checkpoint().map(\.kind)
    noteHeld(events)
    try bound.note(events, offset: offset, wasSettling: wasSettling) {
      TimeInterval(try node.storedBucketMilliseconds()) / 1000
    }
    if !node.state.refusesWork {
      if wasSettling { settlesEnded += 1 }
      bound.check(lead: guarded - TimeInterval(Fleet.start) - elapsed, elapsed: elapsed, starts: starts)
    }
  }
  /// Moves the system clock by `seconds` beyond true time, and lets `passing` pass on every clock.
  func move(_ node: GuardedNode, system seconds: TimeInterval, passing: TimeInterval = 0) {
    node.system.advance(by: seconds + passing)
    node.boot.advance(by: .seconds(passing))
    node.monotonic.advance(by: .seconds(passing))
    offset += seconds
  }
  for _ in 0..<actions {
    let choice = random.unit()
    if choice >= 0.9 {
      // A restart: the process stops, and the next opens the database once this one has let it go.
      _ = try node?.clockGuard.flush()
      node = nil
      let stopped = (30 * random.unit()).rounded()
      system.advance(by: stopped)
      boot.advance(by: .seconds(stopped))
      if random.unit() < 0.3 { boot.reboot() }
      let restarted = try GuardedNode(in: directory, system: system, boot: boot, settings: settings)
      if let measure { restarted.clockGuard.observeAgreement(measure) }
      starts += 1
      node = restarted
      let events = try restarted.clockGuard.checkpoint().map(\.kind)
      noteHeld(events)
      try bound.note(events, offset: offset, wasSettling: false) {
        TimeInterval(try restarted.storedBucketMilliseconds()) / 1000
      }
      try read(restarted, wasSettling: restarted.state == .unconfirmed)
      continue
    }
    let current = try #require(node)
    let wasSettling = current.state == .unconfirmed
    if choice < 0.18 {
      move(current, system: limit * (1 + 2 * random.unit()))
    } else if choice < 0.26 {
      move(current, system: -2 * limit * random.unit())
    } else if choice < 0.44 {
      move(current, system: 0.6 * limit * random.unit())
    } else if choice < 0.5 {
      // While a step settles: hold, creep to just within what the drain allows since the clock held, in readings
      // under the limit, then step back the limit, the spread's worth more so no stall measures it short. A disputed
      // settle holds longer, so the drain allows more than the readings' uncertainty at the widest spread.
      if wasSettling {
        let holds = measure == .disputes ? 12 * settle : 0.9 * settle
        move(current, system: 0, passing: (holds * random.unit()).rounded())
        try read(current, wasSettling: true)
        let allowed = limit + drainRate * (now() - held.at) - spreadSeconds - 0.003
        let creep = allowed - (offset - held.offset)
        if creep > 0, creep < 3 * limit {
          for _ in 0..<3 {
            let settling = current.state == .unconfirmed
            move(current, system: creep / 3)
            try read(current, wasSettling: settling)
          }
        }
        let settling = current.state == .unconfirmed
        move(current, system: -limit - spreadSeconds)
        if settling, offset < held.offset { held = (offset, now()) }
        try read(current, wasSettling: settling)
        continue
      }
      move(current, system: 0.6 * limit * random.unit())
    } else if choice < 0.65 {
      move(current, system: 0, passing: (1 + 10 * random.unit()).rounded())
    } else if choice < 0.7 {
      // While the node takes work: fill the bucket to just under the limit, a spread short so no stall catches it,
      // so guarded time leads as far as the bound lets it.
      let room = limit - TimeInterval(try current.storedBucketMilliseconds()) / 1000 - spreadSeconds - 0.002
      if !current.state.refusesWork, room > 0 {
        move(current, system: room)
      } else {
        move(current, system: 0, passing: 1)
      }
    } else if choice < 0.8 {
      let hold = (settle * (0.9 + 0.3 * random.unit())).rounded()
      move(current, system: hold * 0.005 * random.unit(), passing: hold)
    } else if choice < 0.85 {
      move(current, system: 30 * 0.05 * random.unit(), passing: 30)
    } else {
      measure = random.unit() < 0.5 ? .disputes : .agrees
      current.clockGuard.observeAgreement(try #require(measure))
    }
    try read(current, wasSettling: wasSettling)
  }
  return (bound.worst, settlesEnded)
}

/// SplitMix64: a small deterministic generator, so a failing seed replays the same run.
private struct SplitMix64 {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  /// A value from 0 up to 1.
  mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
}

/// Whatever the clock does, guarded time never leads true time by more than the bound while the node takes work:
/// at the defaults, at the least limit with the widest spread, and with a long settle and the least spread.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ClockGuardSettings.defaults, clockSettings(limit: 1, settle: 120, spread: 250),
    clockSettings(limit: 1, settle: 600, spread: 1),
  ])
func guardedTimeNeverLeadsPastTheBoundWhileTakingWork(settings: ClockGuardSettings) throws {
  var settlesEnded = 0
  for seed in 1...UInt64(8) {
    let run = try leadBoundExcess(settings: settings, seed: seed, actions: 60)
    #expect(run.excess < 0, "seed \(seed)")
    settlesEnded += run.settlesEnded
  }
  #expect(settlesEnded > 0)
}
