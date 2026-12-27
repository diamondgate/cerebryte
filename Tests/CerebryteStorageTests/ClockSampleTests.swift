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

/// A reading whose every sample stalls past the limit uses the tightest as it is, and it is judged as any reading
/// is: the stall it holds shows as a step, so the guard refuses work for it, and the reading is noted for the node to
/// log and count. Before the read of the system clock, the stall puts that read ahead of the sample's midpoint, a
/// step at once, which the next reading undoes; after it, behind, so the next reading sees the clock step ahead.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      StallingClock.Point.beforeReading, 60, ClockState.ok,
      [ClockEvent.Kind.steppedForward, .stateChanged, .stateChanged]
    ),
    (.afterReading, 50, .unconfirmed, [.steppedForward, .stateChanged]),
  ] as [(StallingClock.Point, Int64, ClockState, [ClockEvent.Kind])])
func aReadingWhoseEverySampleStallsIsJudgedAsItIs(
  point: StallingClock.Point, guarded: Int64, next: ClockState, events: [ClockEvent.Kind]
) throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(in: directory, system: ManualClock(Fleet.start))
  node.pass(10)
  _ = try node.clockGuard.checkpoint()
  // The tightest sample is the second, its monotonic reads 20 s apart.
  node.reads.stall([.seconds(40), .seconds(20), .seconds(30), .seconds(50)], point)
  #expect(wholeSeconds(node.clockGuard.clock.now()) == Fleet.start + guarded)
  #expect(node.reads.armedReads == 0)
  #expect(node.state == next)
  #expect(try node.clockGuard.checkpoint().map(\.kind) == events)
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

/// A boot clock whose armed reads stall before they read, as a process descheduled there is: time passes on every
/// clock the test moves.
private final class StallingBootClock: BootClock {
  private let clock: ManualBootClock
  private let passing: @Sendable (Duration) -> Void
  private let armed = Mutex<[Duration]>([])

  init(_ clock: ManualBootClock, passing: @escaping @Sendable (Duration) -> Void) {
    self.clock = clock
    self.passing = passing
  }

  func stall(_ stalls: [Duration]) { armed.withLock { $0.append(contentsOf: stalls) } }

  func now() -> BootReading? {
    if let stall = armed.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { passing(stall) }
    return clock.now()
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

private let pendingJudging: Comment =
  "pending a decision on how a step within a sample's spread, and an exhausted reading, are judged (#254)"

/// A node with the least backwards limit, 1 s, and the widest spread limit, 500 ms.
private func wideNode(_ directory: TemporaryDirectory) throws -> GuardedNode {
  try GuardedNode(
    in: directory, system: ManualClock(Fleet.start),
    settings: clockSettings(limit: 1, settle: 120, spread: 500))
}

/// A real step of exactly the limit is seen though a stall within the spread limit, after the system clock's read,
/// puts that read behind the sample's midpoint.
@Test(.timeLimit(.minutes(1)), .disabled(pendingJudging))
func aStepAtTheLimitIsSeenThoughAStallWithinTheSpreadHidesPartOfIt() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.system.advance(by: 1.0)
  node.reads.stall([.milliseconds(500)], .afterReading)
  _ = node.clockGuard.clock.now()
  node.reads.stall([.milliseconds(500)], .afterReading)
  #expect(node.state == .unconfirmed)
  for _ in 0..<5 { node.pass(1) }
  #expect(try node.clockGuard.checkpoint().map(\.kind).contains(.steppedForward))
}

/// A real step past the limit is seen though every reading after it stalls within the spread limit, after the
/// system clock's read.
@Test(.timeLimit(.minutes(1)), .disabled(pendingJudging))
func aStepPastTheLimitIsSeenThoughEveryReadingStallsWithinTheSpread() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.system.advance(by: 1.2)
  for _ in 0..<20 {
    node.reads.stall([.milliseconds(500)], .afterReading)
    _ = node.clockGuard.clock.now()
  }
  node.reads.stall([.milliseconds(500)], .afterReading)
  #expect(node.state == .unconfirmed)
  node.reads.stall([.milliseconds(500)], .afterReading)
  #expect(try node.clockGuard.checkpoint().map(\.kind).contains(.steppedForward))
}

/// A real step past the limit is seen though stalls within the spread limit first put every read ahead of its
/// sample's midpoint, long enough for the drift bucket to drain, and then behind it.
@Test(.timeLimit(.minutes(1)), .disabled(pendingJudging))
func aStepIsSeenThoughStallsWithinTheSpreadSwingFromAheadToBehind() throws {
  let directory = try TemporaryDirectory()
  let node = try wideNode(directory)
  node.pass(10)
  node.reads.stall([.milliseconds(500)], .beforeReading)
  _ = node.clockGuard.clock.now()
  // What the stalls put in the bucket, 0.25 s, drains at 500 parts per million in 500 s. Every reading from here
  // to the step stalls before its read, so the bias holds: a clean reading, such as an unarmed checkpoint, would
  // undo it.
  for _ in 0..<60 {
    node.system.advance(by: 20)
    node.boot.advance(by: .seconds(20))
    node.monotonic.advance(by: .seconds(20))
    node.reads.stall([.milliseconds(500)], .beforeReading)
    _ = node.clockGuard.clock.now()
  }
  node.system.advance(by: 1.45)
  for _ in 0..<5 {
    node.reads.stall([.milliseconds(500)], .afterReading)
    _ = node.clockGuard.clock.now()
  }
  node.reads.stall([.milliseconds(500)], .afterReading)
  #expect(node.state == .unconfirmed)
  node.reads.stall([.milliseconds(500)], .afterReading)
  #expect(try node.clockGuard.checkpoint().map(\.kind).contains(.steppedForward))
}

/// A reading that runs out of tries refuses work, though its stalls, after the system clock's read, would hide a
/// real step of 8 s, past the 5 s limit, that came with it.
@Test(.timeLimit(.minutes(1)), .disabled(pendingJudging))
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
