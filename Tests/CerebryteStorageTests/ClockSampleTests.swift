import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@_spi(Testing) @testable import CerebryteStorage

// The guard reads its clocks as one sample (docs/spec/time.md, "One sample"): the monotonic clock, the system clock,
// then the monotonic clock again, taken again while the two monotonic reads are further apart than the spread limit.

/// A stall between the reads, far longer than the backwards limit, is time passing, not a step: the guard takes the
/// sample again and stays confirmed, whichever side of the system clock's read the stall falls.
@Test(
  .timeLimit(.minutes(1)), arguments: [StallingClock.Point.beforeReading, StallingClock.Point.afterReading])
func aStallBetweenTheReadsIsNotTakenForAStep(point: StallingClock.Point) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.reads.stall([.seconds(30)], point)
  #expect(node.now == Fleet.start + 40)
  #expect(node.state == .ok)
  node.pass(10)
  #expect(node.now == Fleet.start + 50)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started])
  #expect(node.clockGuard.takeReads() == ClockReads(retries: 1))
}

/// A stall in the start's own reading is not taken for a step at the next reading either: a restart within one boot,
/// the boot clock saying the time passed, adopts it at once.
@Test(.timeLimit(.minutes(1))) func aStallInTheStartsReadingIsNotTakenForAStep() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    _ = try node.clockGuard.flush()
  }
  let node = try GuardedNode(in: directory, system: system, boot: boot, startStalls: [.seconds(30)])
  #expect(node.reads.armedReads == 0)
  #expect(node.clockGuard.takeReads() == ClockReads(retries: 1))
  node.pass(10)
  #expect(node.now == Fleet.start + 50)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started])
}

/// The issue's check: a following guard's clock moved forward between its reads, as a test moves it while a sweep
/// reads it, is taken as time passing, never as a step that leaves the guard `unconfirmed`.
@Test(.timeLimit(.minutes(1)), arguments: [[Duration.seconds(300)], [.zero, .seconds(300)]])
func aFollowingClockMovedBetweenTheReadsIsTimePassing(stalls: [Duration]) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let reads = StallingClock(system) { system.advance(by: $0) }
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: system.unixSeconds)
  let clockGuard = try ClockGuard(
    store: ClockMarkStore(database: database), followingSystem: reads,
    markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  reads.stall(stalls, .afterReading)
  #expect(wholeSeconds(clockGuard.clock.now()) == Fleet.start + 300)
  #expect(reads.armedReads == 0)
  #expect(clockGuard.status.state == .ok)
  #expect(try clockGuard.checkpoint().map(\.kind) == [.started])
}

/// A sample taken again uses its own reads of both clocks, never one clock's from the sample before: guarded time is
/// the system clock it read, and nothing later shows a step. Its own spread, within the limit, is taken at once.
@Test(.timeLimit(.minutes(1))) func aSampleTakenAgainUsesItsOwnReadsOfBothClocks() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.reads.stall([.seconds(30), .milliseconds(4)], .afterReading)
  #expect(node.clockGuard.clock.now().timeIntervalSince1970 == TimeInterval(Fleet.start + 40))
  #expect(node.reads.armedReads == 0)
  #expect(node.state == .ok)
  node.pass(100)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started])
  #expect(node.clockGuard.takeReads() == ClockReads(retries: 1))
}

/// A real forward step is still seen at the backwards limit, whether or not a stall makes the reading take another
/// sample: the guard goes `unconfirmed` on its old timeline.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aRealForwardStepIsStillSeenAtTheLimit(stalled: Bool) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.reads.stall(stalled ? [.seconds(30)] : [], .afterReading)
  node.step(5)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + (stalled ? 40 : 10))
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started, .steppedForward, .stateChanged])
}

/// A real step back is still seen at the backwards limit: back by the limit the guard holds at its mark, and back
/// past it, it is `behind`.
@Test(.timeLimit(.minutes(1))) func aRealStepBackIsStillSeenAtTheLimit() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  node.step(-5)
  #expect(
    node.clockGuard.status == ClockStatus(state: .holding, highWater: Fleet.start + 10, behindSeconds: 5))
  node.step(-1)
  #expect(
    node.clockGuard.status == ClockStatus(state: .behind, highWater: Fleet.start + 10, behindSeconds: 6))
}

/// A reading whose every sample stalls past the spread limit uses the tightest, but neither moves guarded time nor
/// becomes the next reading's baseline: the guard is `unconfirmed`, guarded time stands at the last reading within
/// the limit, and the next reading within it is judged against that one. Here the stall was time passing, so the
/// next reading finds no step, whichever side of the system clock's read it fell. The reading is noted for the node
/// to log and count.
@Test(
  .timeLimit(.minutes(1)), arguments: [StallingClock.Point.beforeReading, StallingClock.Point.afterReading])
func aReadingWhoseEverySampleStallsHoldsGuardedTimeUntilOneWithinTheSpread(point: StallingClock.Point) throws
{
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  _ = try node.clockGuard.checkpoint()
  // The tightest sample is the second, its monotonic reads 20 s apart.
  node.reads.stall([.seconds(40), .seconds(20), .seconds(30), .seconds(50)], point)
  #expect(wholeSeconds(node.clockGuard.clock.now()) == Fleet.start + 10)
  #expect(node.reads.armedReads == 0)
  #expect(node.now == Fleet.start + 150)
  #expect(node.state == .ok)
  let events = try node.clockGuard.checkpoint()
  #expect(events.map(\.kind) == [.stateChanged, .stateChanged])
  #expect(events.map { [$0.from, $0.to] } == [[.ok, .unconfirmed], [.unconfirmed, .ok]])
  #expect(events.map(\.byExhaustedReading) == [true, true])
  let reads = node.clockGuard.takeReads()
  #expect(reads == ClockReads(retries: 3, exhausted: 1, widestExhaustedSpread: .seconds(20)))
  #expect(node.clockGuard.takeReads() == ClockReads())

  let metrics = MetricRegistry.forTests()
  metrics.countClockReads(reads)
  #expect(metrics.value(MetricCatalog.clockReadRetriesTotal) == 3)
  #expect(metrics.value(MetricCatalog.clockReadExhaustedTotal) == 1)
  #expect(
    ClockReport(settings: .defaults).report(reads)
      == ClockReport.Line(
        token: "clock_read_exhausted", isWarning: true,
        metadata: [
          "readings": "1", "max_spread_milliseconds": "20000", "limit_milliseconds": "10", "tries": "4",
        ]))
}

/// The readings that ran out of tries since the last write make one line: how many, and the widest spread of the
/// samples they used, rounded up, so a spread just past the limit never reads as within it. With none, no line.
@Test(.timeLimit(.minutes(1))) func exhaustedReadingsAreReportedAsOneLine() {
  let report = ClockReport(settings: .defaults)
  var reads = ClockReads(retries: 6)
  reads.noteExhausted(spread: .microseconds(10_001))
  reads.noteExhausted(spread: .milliseconds(9))
  #expect(reads == ClockReads(retries: 6, exhausted: 2, widestExhaustedSpread: .microseconds(10_001)))
  let line = report.report(reads)
  #expect(line?.metadata["readings"] == "2")
  #expect(line?.metadata["max_spread_milliseconds"] == "11")
  #expect(report.report(ClockReads(retries: 2)) == nil)
}

// MARK: - The boot clock

/// A boot clock whose armed reads stall before they read, or after, as a process descheduled there is: time passes
/// on every clock the test moves.
private final class StallingBootClock: BootClock {
  private let clock: ManualBootClock
  private let passing: @Sendable (Duration) -> Void
  private let armed = Mutex<[(stall: Duration, point: StallingClock.Point)]>([])

  init(_ clock: ManualBootClock, passing: @escaping @Sendable (Duration) -> Void) {
    self.clock = clock
    self.passing = passing
  }

  func stall(_ stalls: [Duration], _ point: StallingClock.Point = .beforeReading) {
    armed.withLock { $0.append(contentsOf: stalls.map { ($0, point) }) }
  }

  func now() -> BootReading? {
    let next = armed.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    if let next, next.point == .beforeReading { passing(next.stall) }
    let now = clock.now()
    if let next, next.point == .afterReading { passing(next.stall) }
    return now
  }
}

/// A step made while the node was stopped is seen at its start within the boot, though the start's read of the boot
/// clock stalls: that read is in the start's sample, so the stall is taken again rather than for time that passed.
@Test(.timeLimit(.minutes(1)), arguments: [0, 3] as [Int64])
func aStepWhileStoppedIsSeenThoughTheStartsBootReadStalls(stallSeconds: Int64) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    _ = try node.clockGuard.flush()
  }
  // Stopped for 60 s, its system clock stepped 6 s forward meanwhile: past the 5 s limit.
  system.advance(by: 66)
  boot.advance(by: .seconds(60))
  let monotonic = ManualSleepClock()
  let stalling = StallingBootClock(boot) { stall in
    system.advance(by: stall)
    boot.advance(by: stall)
    monotonic.advance(by: stall)
  }
  stalling.stall([.seconds(stallSeconds)])
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: system.unixSeconds)
  let clockGuard = try ClockGuard(
    store: ClockMarkStore(database: database), system: system, monotonic: monotonic, boot: stalling,
    markWriteInterval: ClockGuard.workerMarkWriteInterval)
  #expect(clockGuard.takeReads() == ClockReads(retries: stallSeconds > 0 ? 1 : 0))
  #expect(clockGuard.status.state == .unconfirmed)
  #expect(try clockGuard.checkpoint().map(\.kind) == [.started, .steppedForward])
}

/// A stall at a mark write's read of the boot clock is not taken for a step at the next start within the boot: the
/// write reads the boot clock in its sample, so the system and boot clocks it writes were read together.
@Test(.timeLimit(.minutes(1))) func aStallAtAMarkWritesBootReadIsNotTakenForAStepAtTheNextStart() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let monotonic = ManualSleepClock()
    let stalling = StallingBootClock(boot) { stall in
      system.advance(by: stall)
      boot.advance(by: stall)
      monotonic.advance(by: stall)
    }
    let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: system.unixSeconds)
    let clockGuard = try ClockGuard(
      store: ClockMarkStore(database: database), system: system, monotonic: monotonic, boot: stalling,
      markWriteInterval: ClockGuard.workerMarkWriteInterval)
    system.advance(by: 10)
    boot.advance(by: .seconds(10))
    monotonic.advance(by: .seconds(10))
    stalling.stall([.seconds(30)])
    _ = try clockGuard.flush()
    #expect(clockGuard.takeReads() == ClockReads(retries: 1))
  }
  system.advance(by: 60)
  boot.advance(by: .seconds(60))
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started])
}

/// A restart within the boot while a step seen only with each reading's uncertainty settles sees the step again,
/// though the settling mark write's own reading stalls after its read of the boot clock: that write's time is put
/// back by its own reading's uncertainty as well as the step's baseline's, so the boot clock it stores is not read
/// later than the system clock it is paired with by more than the write allows for.
@Test(.timeLimit(.minutes(1))) func aRestartSeesASettlingStepThoughItsMarkWriteStallsAfterTheBootRead() throws
{
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  let settings = clockSettings(limit: 1, settle: 120, spread: 250)
  do {
    let monotonic = ManualSleepClock()
    let pass: @Sendable (Duration) -> Void = { stall in
      system.advance(by: stall)
      boot.advance(by: stall)
      monotonic.advance(by: stall)
    }
    let reads = StallingClock(system, passing: pass)
    let stalling = StallingBootClock(boot, passing: pass)
    let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: system.unixSeconds)
    let clockGuard = try ClockGuard(
      store: ClockMarkStore(database: database), system: reads, monotonic: monotonic, boot: stalling,
      settings: settings, markWriteInterval: ClockGuard.workerMarkWriteInterval)
    pass(.seconds(10))
    _ = clockGuard.clock.now()
    reads.stall([.milliseconds(250)], .beforeReading)
    _ = clockGuard.clock.now()
    system.advance(by: 1)
    _ = clockGuard.clock.now()
    pass(.seconds(1))
    #expect(clockGuard.status.state == .unconfirmed)
    stalling.stall([.milliseconds(250)], .afterReading)
    _ = try clockGuard.flush()
  }
  system.advance(by: 300)
  boot.advance(by: .seconds(300))
  let node = try GuardedNode(in: directory, system: system, boot: boot, settings: settings)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started, .steppedForward])
}

// MARK: - Quarantine

/// Completing a quarantine reads the clocks as one sample, as every reading does: the time that passed since the
/// last reading is written as the mark, and a stall in that reading is not taken for a step.
@Test(.timeLimit(.minutes(1))) func completingAQuarantineReadsTheClocksAsOneSample() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  try corrected.apply(try corrected.reset(issuedAt: corrected.raw - 5))
  let node = corrected.node
  #expect(node.state == .quarantined)
  _ = node.clockGuard.takeReads()
  // Time passes with no reading, then the completion's reading stalls 30 s after it reads the system clock.
  node.system.advance(by: 20)
  node.boot.advance(by: .seconds(20))
  node.monotonic.advance(by: .seconds(20))
  node.reads.stall([.seconds(30)], .afterReading)
  let events = try node.clockGuard.completeQuarantine()
  #expect(events.map(\.kind) == [.quarantineCompleted])
  #expect(events.last?.to == .ok)
  #expect(try node.storedMark() == StoredMarkRow(highWater: corrected.raw + 50, quarantined: false))
  #expect(node.clockGuard.takeReads() == ClockReads(retries: 1))
  #expect(node.state == .ok)
  #expect(try node.clockGuard.checkpoint().isEmpty)
}

// MARK: - Judging within a sample's spread

/// Guarded time, to the fraction of a second, as seconds past `Fleet.start`: read with a reading of the clocks.
private func guardedSeconds(_ node: GuardedNode) -> TimeInterval {
  node.clockGuard.clock.now().timeIntervalSince1970 - TimeInterval(Fleet.start)
}

/// A node with the least backwards limit, 1 s, and the widest spread limit, 250 ms.
private func wideNode(_ directory: TemporaryDirectory) throws -> GuardedNode {
  try GuardedNode(
    in: directory, system: ManualClock(Fleet.start),
    settings: clockSettings(limit: 1, settle: 120, spread: 250))
}

/// A real step of exactly the limit is seen though a stall within the spread limit, after the system clock's read,
/// puts that read behind the sample's midpoint.
@Test(.timeLimit(.minutes(1)))
func aStepAtTheLimitIsSeenThoughAStallWithinTheSpreadHidesPartOfIt() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.system.advance(by: 1.0)
  node.reads.stall([.milliseconds(250)], .afterReading)
  _ = node.clockGuard.clock.now()
  node.reads.stall([.milliseconds(250)], .afterReading)
  #expect(node.state == .unconfirmed)
  for _ in 0..<5 { node.pass(1) }
  #expect(try node.clockGuard.checkpoint().map(\.kind).contains(.steppedForward))
}

/// A real step past the limit is seen though every reading after it stalls within the spread limit, after the
/// system clock's read.
@Test(.timeLimit(.minutes(1)))
func aStepPastTheLimitIsSeenThoughEveryReadingStallsWithinTheSpread() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.system.advance(by: 1.1)
  for _ in 0..<20 {
    node.reads.stall([.milliseconds(250)], .afterReading)
    _ = node.clockGuard.clock.now()
  }
  node.reads.stall([.milliseconds(250)], .afterReading)
  #expect(node.state == .unconfirmed)
  node.reads.stall([.milliseconds(250)], .afterReading)
  #expect(try node.clockGuard.checkpoint().map(\.kind).contains(.steppedForward))
}

/// A real step past the limit is seen though stalls within the spread limit first put every read ahead of its
/// sample's midpoint, long enough for the drift bucket to drain, and then behind it.
@Test(.timeLimit(.minutes(1)))
func aStepIsSeenThoughStallsWithinTheSpreadSwingFromAheadToBehind() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.reads.stall([.milliseconds(250)], .beforeReading)
  _ = node.clockGuard.clock.now()
  // What the stalls put in the bucket, 0.125 s, drains at 500 parts per million in 250 s. Every reading from here
  // to the step stalls before its read, so the bias holds: a clean reading, such as an unarmed checkpoint, would
  // undo it.
  for _ in 0..<60 {
    node.system.advance(by: 20)
    node.boot.advance(by: .seconds(20))
    node.monotonic.advance(by: .seconds(20))
    node.reads.stall([.milliseconds(250)], .beforeReading)
    _ = node.clockGuard.clock.now()
  }
  node.system.advance(by: 1.2)
  for _ in 0..<5 {
    node.reads.stall([.milliseconds(250)], .afterReading)
    _ = node.clockGuard.clock.now()
  }
  node.reads.stall([.milliseconds(250)], .afterReading)
  #expect(node.state == .unconfirmed)
  node.reads.stall([.milliseconds(250)], .afterReading)
  #expect(try node.clockGuard.checkpoint().map(\.kind).contains(.steppedForward))
}

/// A real step of exactly the limit is seen though a stall within the spread limit put the baseline reading's system
/// clock ahead of its midpoint, and another puts this one's behind: the step is measured short by both readings'
/// uncertainty, 0.25 s, so both are counted.
@Test(.timeLimit(.minutes(1))) func aStepAtTheLimitIsSeenThoughStallsPutTheTwoReadingsApart() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.reads.stall([.milliseconds(250)], .beforeReading)
  _ = node.clockGuard.clock.now()
  node.system.advance(by: 1.0)
  node.reads.stall([.milliseconds(250)], .afterReading)
  _ = node.clockGuard.clock.now()
  node.reads.stall([.milliseconds(250)], .afterReading)
  #expect(node.state == .unconfirmed)
  // On the old timeline: the baseline's 10.25 s, read 0.125 s after its sample's midpoint, plus the 0.75 s since.
  #expect(guardedSeconds(node) == 10.875)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().map(\.kind).contains(.steppedForward))
}

/// A step the guard sees only once each reading's uncertainty is counted is not undone by the very next reading: the
/// old timeline it measures from is as uncertain as the baseline it was taken from, but the mark it must stand the
/// limit past is not. Guarded time stays on the old timeline, at the monotonic clock's pace, whose start is the
/// baseline's midpoint.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (1, 250, 1.0), (5, 10, 5.001), (5, 10, 5.004),
  ] as [(Int64, Int64, TimeInterval)])
func aStepSeenWithTheBaselinesUncertaintyIsNotUndoneByTheNextReading(
  limit: Int64, spread: Int64, step: TimeInterval
) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(
    in: directory, system: ManualClock(Fleet.start),
    settings: clockSettings(limit: limit, settle: 120, spread: spread))
  node.pass(10)
  node.reads.stall([.milliseconds(spread)], .beforeReading)
  let stall = TimeInterval(spread) / 1000
  #expect(abs(guardedSeconds(node) - (10 + stall)) < 1e-6)
  node.system.advance(by: step)
  let timeline = 10 + stall + stall / 2
  #expect(abs(guardedSeconds(node) - timeline) < 1e-6)
  #expect(abs(guardedSeconds(node) - timeline) < 1e-6)
  #expect(node.state == .unconfirmed)
  node.pass(1)
  #expect(abs(guardedSeconds(node) - (timeline + 1)) < 1e-6)
  #expect(node.state == .unconfirmed)
  let events = try node.clockGuard.checkpoint()
  #expect(events.map(\.kind) == [.started, .steppedForward, .stateChanged])
  #expect(events.last?.to == .unconfirmed)
  #expect(events.last?.byExhaustedReading == false)
}

/// A step of exactly the limit is seen at the default settings with the wall clock near 1.8e9 s, where its sum with
/// a 10 ms spread's uncertainty, 0.005 s, which binary cannot hold exactly, rounds below the limit: the comparison
/// leans to flagging by a microsecond, far less than any spread. The next reading does not undo it either.
@Test(.timeLimit(.minutes(1))) func aStepOfExactlyTheLimitIsSeenWhereRoundingWouldLoseIt() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  #expect(Fleet.start == 1_800_000_000)
  node.pass(10)
  node.reads.stall([.milliseconds(10)], .beforeReading)
  _ = node.clockGuard.clock.now()
  node.system.advance(by: 5)
  _ = node.clockGuard.clock.now()
  #expect(node.state == .unconfirmed)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started, .steppedForward, .stateChanged])
}

/// A restart within the boot while a step seen only with each reading's uncertainty settles sees the step again:
/// the mark is written with the old timeline less its uncertainty, which the start then measures from exactly.
@Test(.timeLimit(.minutes(1)), arguments: [1.0, 1.1])
func aRestartWhileAStepSeenWithItsUncertaintySettlesSeesItAgain(step: TimeInterval) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(
      in: directory, system: system, boot: boot, settings: clockSettings(limit: 1, settle: 120, spread: 250))
    node.pass(10)
    node.reads.stall([.milliseconds(250)], .beforeReading)
    _ = node.clockGuard.clock.now()
    node.system.advance(by: step)
    _ = node.clockGuard.clock.now()
    node.pass(1)
    #expect(node.state == .unconfirmed)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: 300)
  boot.advance(by: .seconds(300))
  let restarted = try GuardedNode(
    in: directory, system: system, boot: boot, settings: clockSettings(limit: 1, settle: 120, spread: 250))
  #expect(restarted.state == .unconfirmed)
  #expect(try restarted.clockGuard.checkpoint().map(\.kind) == [.started, .steppedForward])
}

/// A reading that runs out of tries refuses work, though its stalls, after the system clock's read, would hide a
/// real step of 8 s, past the 5 s limit, that came with it.
@Test(.timeLimit(.minutes(1)))
func anExhaustedReadingRefusesWorkThoughItsStallsHideAStep() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  _ = try node.clockGuard.checkpoint()
  node.system.advance(by: 8)
  node.reads.stall([.seconds(8), .seconds(8), .seconds(8), .seconds(8)], .afterReading)
  _ = node.clockGuard.clock.now()
  node.reads.stall([.seconds(8), .seconds(8), .seconds(8), .seconds(8)], .afterReading)
  #expect(node.state == .unconfirmed)
  #expect(node.state.refusesWork)
}

// MARK: - Exhausted readings

/// Four stalls of 8 s after the system clock is read: every sample of the reading they fall in is 8 s apart, past
/// the default spread limit of 10 ms.
private let exhaustingStalls: [Duration] = [.seconds(8), .seconds(8), .seconds(8), .seconds(8)]

/// A step an exhausted reading masks is seen by the next reading within the spread limit: the exhausted reading was
/// never the baseline, so the next is judged against the last reading within the limit.
@Test(.timeLimit(.minutes(1))) func aStepAnExhaustedReadingMasksIsSeenByTheNextReadingWithinTheSpread() throws
{
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  _ = try node.clockGuard.checkpoint()
  node.system.advance(by: 8)
  node.reads.stall(exhaustingStalls, .afterReading)
  #expect(node.now == Fleet.start + 10)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 42)
  #expect(
    try node.clockGuard.checkpoint().map(\.kind) == [.stateChanged, .steppedForward])
  #expect(try node.events().last == "stepped_forward")
}

/// A step an exhausted reading masks, with the mark written while the latest reading is exhausted and the node
/// restarted before any reading within the spread limit, is still seen at the start: the write stores the system and
/// boot clocks of the last reading within the limit, both read in that one sample, never those of the exhausted one,
/// which can hold the step.
@Test(.timeLimit(.minutes(1))) func aStepMaskedByAnExhaustedReadingBeforeARestartIsSeenAtTheStart() throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    _ = try node.clockGuard.flush()
    node.system.advance(by: 8)
    node.reads.stall(exhaustingStalls, .afterReading)
    #expect(node.state == .unconfirmed)
    node.reads.stall(exhaustingStalls, .afterReading)
    #expect(try node.clockGuard.flush().map(\.kind) == [.stateChanged])
    #expect(try node.storedMark() == StoredMarkRow(highWater: Fleet.start + 10, quarantined: false))
  }
  let restarted = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(restarted.state == .unconfirmed)
  let started = try restarted.clockGuard.checkpoint()
  #expect(started.map(\.kind) == [.started, .steppedForward])
  #expect(started.last?.seconds == 8)
}

/// A start whose reading is exhausted begins `unconfirmed` at the stored mark, and its first reading within the
/// spread limit is judged as the start would have been: time that passed while it was stopped is adopted, and a step
/// meanwhile is a step. A mark written before that reading keeps the clocks written with it.
@Test(.timeLimit(.minutes(1)), arguments: [(0, ClockState.ok), (6, .unconfirmed)] as [(Int64, ClockState)])
func aStartWhoseReadingIsExhaustedIsJudgedAtItsFirstReadingWithinTheSpread(step: Int64, judged: ClockState)
  throws
{
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: TimeInterval(60 + step))
  boot.advance(by: .seconds(60))
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot, startStalls: exhaustingStalls)
    node.reads.stall(exhaustingStalls, .afterReading)
    #expect(node.now == Fleet.start + 10)
    node.reads.stall(exhaustingStalls, .afterReading)
    let written = try node.clockGuard.flush()
    #expect(written.map(\.kind) == [.started])
    #expect(written.first?.to == .unconfirmed)
  }
  let node = try GuardedNode(in: directory, system: system, boot: boot)
  #expect(node.state == judged)
  let events = try node.clockGuard.checkpoint()
  #expect(events.map(\.kind) == (step == 0 ? [.started] : [.started, .steppedForward]))
  #expect(node.now == Fleet.start + 166)
}

/// A start whose reading is exhausted, with no restart before its first reading within the spread limit, is judged by
/// that reading as the start would have been.
@Test(.timeLimit(.minutes(1)), arguments: [(0, ClockState.ok), (6, .unconfirmed)] as [(Int64, ClockState)])
func anExhaustedStartIsJudgedByTheNextReadingWithinTheSpread(step: Int64, judged: ClockState) throws {
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(in: directory, system: system, boot: boot)
    node.pass(10)
    _ = try node.clockGuard.flush()
  }
  system.advance(by: TimeInterval(60 + step))
  boot.advance(by: .seconds(60))
  let node = try GuardedNode(in: directory, system: system, boot: boot, startStalls: exhaustingStalls)
  #expect(node.state == judged)
  let events = try node.clockGuard.checkpoint()
  #expect(
    events.map(\.kind) == (step == 0 ? [.started, .stateChanged] : [.started, .steppedForward]))
  #expect(events.first?.to == .unconfirmed)
  #expect(events.first?.highWater == Fleet.start + 10)
  #expect(events.filter { $0.kind == .stateChanged }.allSatisfy { $0.byExhaustedReading })
  #expect(events.filter { $0.kind == .stateChanged }.count == (step == 0 ? 1 : 0))
}

/// A database whose only migration is the clock's: with no history when it applies, it seeds no mark.
private let clockOnlyKind = DatabaseKind(
  name: "clock", applicationID: 0x434C_434B, migrations: ClockMarkStore.migrations)

/// A new node whose start's reading is exhausted holds guarded time at the mark its migrations seeded, which has no
/// boot reading, or, on a database that seeded none, at that reading's system clock. A write before its first
/// reading within the spread limit stores no boot reading either way, so the next start, 5 s or more past the mark,
/// cannot tell time that passed from a step and fails closed: `start_unconfirmed`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(clockNodeKind, 0 as Int64?), (clockOnlyKind, nil)] as [(DatabaseKind, Int64?)])
func aNewNodesExhaustedStartWritesNoBootReadingAndItsNextStartFailsClosed(kind: DatabaseKind, ahead: Int64?)
  throws
{
  let directory = try TemporaryDirectory()
  let system = ManualClock(Fleet.start)
  let boot = ManualBootClock()
  do {
    let node = try GuardedNode(
      in: directory, system: system, boot: boot, kind: kind, startStalls: exhaustingStalls)
    node.reads.stall(exhaustingStalls, .afterReading)
    #expect(node.now == Fleet.start)
    node.reads.stall(exhaustingStalls, .afterReading)
    let written = try node.clockGuard.flush()
    #expect(written.map(\.kind) == [.started])
    #expect(written.first?.seconds == ahead)
    #expect(written.first?.to == .unconfirmed)
    #expect(try node.storedMark() == StoredMarkRow(highWater: Fleet.start, quarantined: false))
  }
  let node = try GuardedNode(in: directory, system: system, boot: boot, kind: kind)
  #expect(node.state == .unconfirmed)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == [.started, .startUnconfirmed])
}

/// A reset whose own reading is exhausted is refused as for a node not `behind`: that reading leaves it
/// `unconfirmed`. The next reading within the spread limit finds it `behind` again, and the reset applies.
@Test(.timeLimit(.minutes(1))) func aResetWhoseReadingIsExhaustedIsRefused() throws {
  let directory = try TemporaryDirectory()
  let corrected = try CorrectedNode(in: directory)
  let reset = try corrected.reset(issuedAt: corrected.raw - 5)
  corrected.node.reads.stall(exhaustingStalls, .beforeReading)
  #expect(throws: ClockResetRefusal.notBehind) { try corrected.apply(reset) }
  #expect(corrected.node.state == .behind)
  try corrected.apply(reset)
  #expect(corrected.node.state == .quarantined)
}

// MARK: - Settling, judged with each reading's uncertainty

/// While a step settles, a further step measured short by a stall within the spread limit, but no less than the
/// limit once each reading's uncertainty is counted, starts the settling again.
@Test(.timeLimit(.minutes(1))) func aFurtherStepWithinTheSpreadStartsTheSettlingAgain() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.step(3)
  #expect(node.state == .unconfirmed)
  node.pass(100)
  node.system.advance(by: 1.0)
  node.reads.stall([.milliseconds(250)], .afterReading)
  _ = node.clockGuard.clock.now()
  #expect(
    try node.clockGuard.checkpoint().map(\.kind) == [
      .started, .steppedForward, .stateChanged, .steppedForward,
    ])
  // 120 s after the first step, but not after the second.
  node.pass(20)
  #expect(node.state == .unconfirmed)
  node.pass(100)
  #expect(node.state == .ok)
}

/// While a step of the limit settles, a stall within the spread limit that puts the system clock less than the
/// limit ahead of the old timeline, but no less once each reading's uncertainty is counted, does not undo it.
@Test(.timeLimit(.minutes(1))) func aStallWithinTheSpreadDoesNotUndoASettlingStep() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.step(1)
  #expect(node.state == .unconfirmed)
  node.pass(5)
  node.reads.stall([.milliseconds(250)], .afterReading)
  _ = node.clockGuard.clock.now()
  node.reads.stall([.milliseconds(250)], .afterReading)
  #expect(node.state == .unconfirmed)
  #expect(node.now == Fleet.start + 15)
}
