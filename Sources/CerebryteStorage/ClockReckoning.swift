import CerebryteProtocol
import Foundation

/// Where a node's clock stands against its mark (docs/spec/time.md, "States"). Raw values are stable and suitable
/// as metric labels.
public enum ClockState: String, Sendable, CaseIterable {
  /// The system clock is at or past the mark.
  case ok
  /// The system clock is behind the mark by no more than the backwards limit: guarded time stands still, work
  /// goes on.
  case holding
  /// The system clock is behind the mark by more than the backwards limit: work is refused.
  case behind
  /// The system clock stepped forward by the backwards limit or more and has not yet settled: the old timeline
  /// goes on at the monotonic clock's pace, and no new work is taken. Also while the latest reading of the clocks
  /// ran out of tries within the spread limit: guarded time stands where the last reading within it left it.
  case unconfirmed
  /// A reset lowered the mark, and the node has not yet completed its quarantine: no new work is taken.
  case quarantined

  /// Whether the node takes no new work in this state.
  public var refusesWork: Bool {
    switch self {
    case .ok, .holding: false
    case .behind, .unconfirmed, .quarantined: true
    }
  }

  /// The reason a node gives for the new work it refuses in this state: the API's problem reason on the
  /// coordinator, and what the worker logs; nil while it takes work.
  public var refusalReason: String? {
    switch self {
    case .ok, .holding: nil
    case .behind: "clock_behind"
    case .unconfirmed: "clock_unconfirmed"
    case .quarantined: "clock_quarantined"
    }
  }
}

/// The guard's standing at one reading.
public struct ClockStatus: Equatable, Sendable {
  public let state: ClockState
  /// The mark: the latest whole second this node's clock has shown, Unix seconds.
  public let highWater: Int64
  /// How far the system clock is behind the mark, in whole seconds; 0 when it is not.
  public let behindSeconds: Int64

  public init(state: ClockState, highWater: Int64, behindSeconds: Int64) {
    self.state = state
    self.highWater = highWater
    self.behindSeconds = behindSeconds
  }
}

/// How long the guard's state has refused new work, in guarded time (docs/spec/time.md, "In the coordinator and the
/// worker"): what the coordinator's queue makes up for once it takes work again.
public struct ClockRefusals: Equatable, Sendable {
  /// Guarded seconds spent refusing new work since the guard was made, in refusals that have ended. A forward step's
  /// refusal includes the step, and a refusal that ends below where it began counts nothing.
  public let refusedSeconds: Int64
  /// Since when, in guarded time, the node has taken new work: when the guard was made, or when its latest refusal
  /// ended. Nil while it refuses.
  public let takingWorkSince: Int64?

  public init(refusedSeconds: Int64, takingWorkSince: Int64?) {
    self.refusedSeconds = refusedSeconds
    self.takingWorkSince = takingWorkSince
  }

  /// A clock that has never refused work: one with no guard.
  public static let neverRefused = ClockRefusals(refusedSeconds: 0, takingWorkSince: .min)
}

/// One entry of the guard's event log, as `clock_events` stores it.
public struct ClockEvent: Equatable, Sendable {
  public enum Kind: String, Sendable, CaseIterable {
    /// The guard started; ``ClockEvent/seconds`` is the system clock less the stored mark, nil with no mark stored.
    case started
    /// ``ClockEvent/seconds`` is how far the system clock is behind the mark.
    case stateChanged = "state_changed"
    /// ``ClockEvent/seconds`` is the size of the step: the most it may have been, each reading's uncertainty
    /// counted.
    case steppedForward = "stepped_forward"
    /// A start found the system clock ahead of the stored mark by the backwards limit or more, with no boot
    /// clock to tell time that passed from a step; ``ClockEvent/seconds`` is how far ahead.
    case startUnconfirmed = "start_unconfirmed"
    /// A restore carried the mark of the database it replaced; ``ClockEvent/seconds`` is how far that raised the
    /// restored mark.
    case restored
    /// Forward steps, each smaller than the backwards limit, added up to it before they drained
    /// (docs/spec/time.md, "Creeping steps"); ``ClockEvent/seconds`` is how far the mark had crept. While a step
    /// settles, they moved the system clock that far ahead of where it held, each reading's uncertainty counted, or
    /// would have filled the bucket that far once adopted: the settle begins again.
    case driftDetected = "drift_detected"
    /// A forward step settled while the node's measure did not agree with its clock (docs/spec/time.md, "Limits"):
    /// it stays `unconfirmed`, and settles again from the next agreeing measure. ``ClockEvent/seconds`` is how far
    /// the system clock is ahead of the old timeline.
    case stepVetoed = "step_vetoed"
    /// A step held for the settle was adopted (docs/spec/time.md, "Forward steps"): ``ClockEvent/seconds`` is how far
    /// the mark jumped. The change of state the adoption makes follows it, unless the node is quarantined: it stays
    /// so, and the adoption makes no change.
    case stepAdopted = "step_adopted"
    case resetApplied = "reset_applied"
    case quarantineCompleted = "quarantine_completed"
  }

  public let kind: Kind
  /// The system clock, whole Unix seconds.
  public let at: Int64
  /// The mark after the event.
  public let highWater: Int64
  public let from: ClockState?
  public let to: ClockState?
  public let seconds: Int64?
  /// For a reset, the mark it replaced.
  public let replacedHighWater: Int64?
  /// Whether a reading that ran out of tries caused this state change, or the next reading within the spread limit
  /// ended what one caused: for the node to log such changes windowed, as a starved process can flap between them at
  /// every reading. Not stored.
  public var byExhaustedReading = false
}

/// What the node's measure of its clock against a reference says of it, against its limit (docs/spec/time.md,
/// "Limits"): a worker's estimate of its offset from the coordinator's clock, bound included.
public enum ClockAgreement: Sendable, Equatable {
  /// Certainly within the limit.
  case agrees
  /// Neither: no measure, or one that reaches past the limit.
  case unsure
  /// Certainly beyond the limit, or too uncertain to be within it.
  case disputes
}

/// The guard's state machine, without storage or locking (docs/spec/time.md, "States"). Every reading passes the
/// system and monotonic clocks to ``observe(system:monotonic:)``, which returns guarded time and queues the events
/// it causes in ``pending``.
struct ClockReckoning: Sendable {
  private enum Condition: Equatable {
    case ok, holding, behind
    case unconfirmed(Settling)
  }

  /// A forward step awaiting adoption.
  private struct Settling: Equatable {
    /// The old timeline when the step was seen, on the system and the monotonic clock.
    let timelineSystem: TimeInterval
    let timelineMonotonic: Duration
    /// The least the old timeline is taken to be when judging whether the system clock is still ahead of it: the
    /// mark when a step was seen, before the step's reading raised it, or, after creeping steps, the timeline without
    /// them.
    let floor: TimeInterval
    /// When the system clock last stepped or moved from where it held, or the measure last came to agree after a
    /// veto; its time is adopted once it has held this long.
    var since: Duration
    /// Whether the settle ended while the measure did not agree, until it agrees again or the clock moves again.
    var vetoed = false
    /// How far either way the old timeline may be off on the monotonic clock: the uncertainty of the reading it
    /// was taken from.
    let uncertainty: TimeInterval
    /// Where the system clock holds: its offset from the old timeline at the reading that began the settle or last
    /// moved it, that reading's monotonic clock, and its uncertainty.
    private(set) var held: TimeInterval
    private(set) var heldAt: Duration
    private(set) var heldUncertainty: TimeInterval
    /// The bucket as the step was seen that the offset held does not count: all of it after a step, none after
    /// creeping steps caught, whose offset counts what the mark adopted of them.
    let carried: TimeInterval

    /// A settle that begins at `reading`, the system clock as far ahead of the old timeline as it then is.
    init(
      timeline: TimeInterval, floor: TimeInterval? = nil, uncertainty: TimeInterval, at reading: Reading,
      carried: TimeInterval
    ) {
      timelineSystem = timeline
      timelineMonotonic = reading.monotonic
      self.floor = floor ?? timeline
      since = reading.monotonic
      self.uncertainty = uncertainty
      held = reading.system - timeline
      heldAt = reading.monotonic
      heldUncertainty = reading.uncertainty
      self.carried = carried
    }

    /// Begins the settle again at `reading`, where the system clock is `offset` ahead of the old timeline. Where it
    /// holds moves there only if the reading is logged as moving forward, or the clock is not ahead of it: a step
    /// back that leaves creep standing begins only the settle's time again, so the creep still counts from where,
    /// and since when, the clock held, and nothing it is not logged for moves where it holds ahead.
    mutating func begin(at reading: Reading, offset: TimeInterval, forward: Bool) {
      since = reading.monotonic
      vetoed = false
      guard forward || offset <= held else { return }
      held = offset
      heldAt = reading.monotonic
      heldUncertainty = reading.uncertainty
    }

    /// The old timeline at the monotonic clock's `monotonic`.
    func track(at monotonic: Duration) -> TimeInterval {
      timelineSystem + ClockReckoning.seconds(monotonic - timelineMonotonic)
    }
  }

  struct Observation: Equatable {
    let system: TimeInterval
    let monotonic: Duration
  }

  /// One sample of the clocks (docs/spec/time.md, "One sample").
  struct Reading: Equatable {
    let system: TimeInterval
    /// The monotonic clock at the sample's midpoint, taken as when the system clock was read.
    let monotonic: Duration
    /// How far either way the midpoint may be from when the system clock was read: half the sample's spread.
    let uncertainty: TimeInterval
    /// The boot clock, read after the system clock.
    let boot: BootReading?
    /// The boot clock read before the system clock, for a reading that judges a start; nil otherwise.
    let startBoot: BootReading?
    /// Whether every sample was further apart than the spread limit: this one, the tightest, judges nothing.
    let exhausted: Bool

    init(
      system: TimeInterval, monotonic: Duration, spread: Duration, boot: BootReading?,
      startBoot: BootReading? = nil, exhausted: Bool = false
    ) {
      self.system = system
      self.monotonic = monotonic
      uncertainty = ClockReckoning.seconds(spread) / 2
      self.boot = boot
      self.startBoot = startBoot
      self.exhausted = exhausted
    }
  }

  /// The clocks when the node fell `behind`, and the mark it fell behind of.
  struct FellBehind: Equatable {
    let clocks: Observation
    let mark: Int64
  }

  let backwardsLimit: Int64
  private let settle: Duration
  /// Seconds the drift bucket drains per second of monotonic time.
  private let drainRate: TimeInterval
  /// What a comparison that counts the readings' uncertainty leans to a step by: seconds near 1.8e9 are held about
  /// 0.24 µs apart, so a sum such as a step of exactly the limit and a 10 ms spread's uncertainty can round below
  /// the limit. Far less than any spread limit.
  static let roundingAllowance: TimeInterval = 1e-6
  /// How far under the limit a bucket is kept that a write or a start would otherwise round to it: the millisecond
  /// it is stored in.
  static let bucketMargin: TimeInterval = 0.001
  /// The drift bucket: seconds the mark has run ahead of the monotonic clock, less what has drained.
  private(set) var drift: TimeInterval
  /// The latest guarded time read, which no later reading goes below. The mark is its whole second.
  private(set) var highWater: TimeInterval
  private(set) var quarantined: Bool
  private var condition: Condition
  /// The latest reading within the spread limit: the baseline the next is judged against.
  private(set) var latest: Reading
  private var last: Observation { Observation(system: latest.system, monotonic: latest.monotonic) }
  /// Whether the latest reading ran out of tries: the node is `unconfirmed` until one within the limit.
  private var readingExhausted = false
  /// The stored mark a start whose reading ran out of tries holds, until a reading within the limit judges it.
  private var awaitingStart: AwaitingStart?
  /// Events not yet written, oldest first.
  var pending: [ClockEvent]
  /// The refusals that have ended, and guarded time when the one under way began; nil while taking work.
  private(set) var refusals = ClockRefusals(refusedSeconds: 0, takingWorkSince: nil)
  private var refusingSince: Int64?
  /// When the node fell `behind` of its mark, kept for as long as that mark stands: through `holding`, `ok` at the
  /// mark itself, and a step past it that is undone before it settles, so stepping the clock to the mark and back
  /// cannot hide a set back. A mark raised past it, which a reset of the old mark no longer matches, or lowered by a
  /// reset ends it.
  private(set) var behindSince: FellBehind?
  /// The node's measure of its clock, for a guard fed one: nil for one never fed, as the coordinator's, which adopts
  /// a settled step and follows its clock as it always has.
  private(set) var agreement: ClockAgreement?

  /// A start whose system clock is the backwards limit or more ahead of the stored mark begins `unconfirmed`,
  /// unless the boot clock shows, within one boot, that the time passed while the node was stopped. The drift
  /// bucket goes on from its stored level: drained by the time the boot clock says passed, and not at all after a
  /// reboot, when the time the start adopts counts into it instead. A start whose reading ran out of tries begins
  /// `unconfirmed` at the stored mark, and its first reading within the limit is judged as the start would have
  /// been.
  init(stored: StoredMark?, reading: Reading, settings: ClockGuardSettings) {
    backwardsLimit = settings.backwardsLimitSeconds
    settle = .seconds(settings.stepSettleSeconds)
    drainRate = TimeInterval(settings.driftDrainPPM) / 1_000_000
    quarantined = stored?.quarantined ?? false
    latest = reading
    pending = []
    highWater = stored.map { TimeInterval($0.highWater) } ?? reading.system
    drift = stored.map { TimeInterval($0.writtenAt.driftMilliseconds) / 1000 } ?? 0
    condition = .ok
    let cause: ClockEvent?
    if reading.exhausted {
      readingExhausted = true
      awaitingStart = AwaitingStart(stored: stored)
      cause = nil
    } else {
      cause = judgeStart(against: stored, at: reading)
    }
    pending.append(
      event(.started, to: state, seconds: stored.map { difference(whole(reading.system), $0.highWater) }))
    if let cause { pending.append(cause) }
    noteBehind()
    beginRefusals()
  }

  /// What a start whose reading ran out of tries holds until a reading within the limit judges it.
  private struct AwaitingStart: Equatable {
    let stored: StoredMark?
  }

  /// Whether the guard still awaits a reading within the limit to judge its start, which reads the boot clock before
  /// the system clock ([``judgeStart(against:at:)``]).
  var awaitsStart: Bool { awaitingStart != nil }

  /// While the guard awaits its start's judging, what a write stores beside the mark: the clocks written with the
  /// stored mark, never those of a reading that ran out of tries.
  var carriedReading: MarkReading? {
    awaitingStart.map { $0.stored?.writtenAt ?? MarkReading(system: highWater, boot: nil, drift: 0) }
  }

  /// Judges a start against the stored mark at `reading`, within the spread limit, its boot clock read before the
  /// system clock; returns the event that says why it is `unconfirmed`, if it is.
  private mutating func judgeStart(against stored: StoredMark?, at reading: Reading) -> ClockEvent? {
    latest = reading
    let system = reading.system
    let monotonic = reading.monotonic
    guard let stored else {
      highWater = max(highWater, system)
      drift = 0
      condition = Self.standing(of: system, against: highWater, limit: backwardsLimit)
      return nil
    }
    let limit = TimeInterval(backwardsLimit)
    let mark = TimeInterval(stored.highWater)
    let sinceWrite = Self.sinceWrite(of: stored, boot: reading.startBoot)
    let carried = TimeInterval(stored.writtenAt.driftMilliseconds) / 1000
    let rate = drainRate
    // Under the limit, as after every reading, once drained: a release before stored the level that caught a creep,
    // and a write from the clocks read when the node fell behind adds back what drained since, either of which can
    // carry the bucket at the limit with nothing adopted to fill it.
    let kept = min(
      sinceWrite.map { Self.drained(carried, by: rate * $0.stopped) } ?? carried, limit - Self.bucketMargin)
    var cause: (kind: ClockEvent.Kind, seconds: Int64)?
    if system >= mark + limit, let sinceWrite, system >= sinceWrite.expected + limit {
      highWater = max(sinceWrite.expected, mark)
      drift = kept
      condition = .unconfirmed(
        Settling(timeline: highWater, uncertainty: reading.uncertainty, at: reading, carried: kept))
      cause = (.steppedForward, whole(system - sinceWrite.expected))
    } else if system >= mark + limit, sinceWrite == nil {
      // After a reboot, or with no boot clock, time that passed and a step look the same.
      highWater = mark
      drift = kept
      condition = .unconfirmed(
        Settling(timeline: mark, uncertainty: reading.uncertainty, at: reading, carried: kept))
      cause = (.startUnconfirmed, whole(system - mark))
    } else {
      let adopted = max(mark, system)
      let level = kept + max(0, adopted - max(mark, sinceWrite?.expected ?? mark))
      // What fills the bucket to the limit is caught, not adopted, so the bucket keeps only what was.
      drift = level >= limit ? kept : level
      if level >= limit {
        highWater = mark
        condition = .unconfirmed(
          Settling(timeline: system - level, uncertainty: reading.uncertainty, at: reading, carried: 0))
        cause = (.driftDetected, whole(level))
      } else {
        highWater = adopted
        condition = Self.standing(of: system, against: adopted, limit: backwardsLimit)
      }
    }
    behindSince = Self.fellBehind(of: stored, sinceWrite: sinceWrite, at: monotonic, limit: backwardsLimit)
    return cause.map { event($0.kind, seconds: $0.seconds) }
  }

  /// When a node that starts within the boot of its last write fell behind, if it had: a mark is written, for as
  /// long as the node's count goes on, with the clocks read when it fell behind ([``reading(of:)``]), its system
  /// clock then more than the limit short of the mark, which no other write leaves.
  private static func fellBehind(
    of stored: StoredMark, sinceWrite: SinceWrite?, at monotonic: Duration, limit: Int64
  ) -> FellBehind? {
    let written = TimeInterval(stored.writtenAt.systemMilliseconds) / 1000
    guard let sinceWrite, difference(stored.highWater, whole(written)) > limit else { return nil }
    return FellBehind(
      clocks: Observation(system: written, monotonic: monotonic - .seconds(sinceWrite.stopped)),
      mark: stored.highWater)
  }

  /// Notes the node falling behind its mark, and the mark raised past the one it fell behind of.
  private mutating func noteBehind() {
    if let since = behindSince, mark > since.mark { behindSince = nil }
    if behindSince == nil, condition == .behind { behindSince = FellBehind(clocks: last, mark: mark) }
  }

  /// Whether the system clock has gone back since the node fell behind: against the monotonic clock, by more than
  /// the backwards limit and what a time service may slew it by in the time, at the drift drain rate.
  var setBackSinceBehind: Bool {
    guard let since = behindSince?.clocks else { return false }
    let elapsed = Self.seconds(last.monotonic - since.monotonic)
    return last.system - since.system < elapsed - TimeInterval(backwardsLimit) - drainRate * elapsed
  }

  /// At the start: a refusal under way from guarded time now, or work taken since then.
  private mutating func beginRefusals() {
    if state.refusesWork {
      refusingSince = mark
    } else {
      refusals = ClockRefusals(refusedSeconds: 0, takingWorkSince: mark)
    }
  }

  /// After a reading or a quarantine's end that may have changed whether the state refuses work.
  private mutating func noteRefusal(from before: ClockState) {
    switch (before.refusesWork, state.refusesWork) {
    case (false, true):
      refusingSince = mark
      refusals = ClockRefusals(refusedSeconds: refusals.refusedSeconds, takingWorkSince: nil)
    case (true, false):
      let span = max(0, difference(mark, refusingSince ?? mark))
      let (total, overflow) = refusals.refusedSeconds.addingReportingOverflow(span)
      refusals = ClockRefusals(refusedSeconds: overflow ? .max : total, takingWorkSince: mark)
      refusingSince = nil
    default:
      break
    }
  }

  /// What a start knows of the time since the mark was written, within one boot: how long the node was stopped,
  /// and where the system clock should be now. Nil after a reboot, or with no boot clock.
  private struct SinceWrite: Equatable {
    let stopped: TimeInterval
    let expected: TimeInterval
  }

  private static func sinceWrite(of stored: StoredMark, boot: BootReading?) -> SinceWrite? {
    guard let boot, let then = stored.writtenAt.boot, boot.bootID == then.bootID, boot.elapsed >= then.elapsed
    else { return nil }
    let stopped = seconds(boot.elapsed - then.elapsed)
    return SinceWrite(
      stopped: stopped, expected: TimeInterval(stored.writtenAt.systemMilliseconds) / 1000 + stopped)
  }

  var state: ClockState {
    if quarantined { return .quarantined }
    if readingExhausted { return .unconfirmed }
    switch condition {
    case .ok: return .ok
    case .holding: return .holding
    case .behind: return .behind
    case .unconfirmed: return .unconfirmed
    }
  }

  /// How far ahead of the old timeline ``highWater`` may be while a step settles: the old timeline's uncertainty and
  /// the latest reading's, which the track it follows carries. Nil while no step settles.
  var settlingUncertainty: TimeInterval? {
    guard case .unconfirmed(let settling) = condition else { return nil }
    return settling.uncertainty + latest.uncertainty
  }

  /// The mark: the whole second of ``highWater``.
  var mark: Int64 { whole(highWater) }

  /// The system clock at the latest reading, whole seconds.
  var system: Int64 { whole(last.system) }

  /// The system clock at the latest reading.
  var systemTime: TimeInterval { last.system }

  var status: ClockStatus {
    ClockStatus(state: state, highWater: mark, behindSeconds: max(0, difference(mark, system)))
  }

  /// Guarded time at `reading`: the system clock, never below an earlier reading, and kept on its old timeline while
  /// a forward step settles. A reading that ran out of tries leaves guarded time and the baseline as they were, and
  /// the node `unconfirmed` until a reading within the limit, which is judged against the baseline.
  mutating func observe(_ reading: Reading) -> TimeInterval {
    defer { noteBehind() }
    let before = state
    // A state change this reading makes is the exhausted reading's: one that ran out of tries, or the first within
    // the limit after one.
    let byExhaustedReading = reading.exhausted || readingExhausted
    if reading.exhausted {
      readingExhausted = true
      noteChange(from: before, byExhaustedReading: true)
      return highWater
    }
    readingExhausted = false
    if let awaiting = awaitingStart {
      awaitingStart = nil
      if let cause = judgeStart(against: awaiting.stored, at: reading) { pending.append(cause) }
      noteChange(from: before, byExhaustedReading: byExhaustedReading)
      return highWater
    }
    let system = reading.system
    let monotonic = reading.monotonic
    let limit = TimeInterval(backwardsLimit)
    let elapsed = Self.seconds(monotonic - last.monotonic)
    let expected = last.system + elapsed
    let step = system - expected
    // Each reading's midpoint may be off by its uncertainty from when its system clock was read, so the step may be
    // as large as `step + uncertainty`, and is judged as that, leaning to a step by the rounding allowance.
    let baselineUncertainty = latest.uncertainty
    let uncertainty = baselineUncertainty + reading.uncertainty + Self.roundingAllowance
    // While the measure disputes the clock, the mark keeps the monotonic clock's pace, and the clock's own path can
    // run ahead of it, until a step or the drift bucket catches up with it: that path's steps are steps, but the
    // old timeline is the mark's.
    let timeline = min(expected, highWater + elapsed)
    let reached = agreement == .disputes ? min(system, highWater + elapsed) : system
    latest = reading
    let settlingStep: Settling? = if case .unconfirmed(let settling) = condition { settling } else { nil }
    let track = settlingStep?.track(at: monotonic)
    var adoptedFrom: Int64?
    // Back inside the limit of the old timeline, each reading's uncertainty counted, a step is undone; otherwise it
    // is adopted once settled. The rounding allowance leans this check to keeping the step, as it leans the step's
    // own check to seeing one; no case is known where it changes the result here, as a step is seen only past the
    // exact floor too.
    if var settling = settlingStep, let track,
      system + settling.uncertainty + reading.uncertainty + Self.roundingAllowance >= track + limit,
      system >= settling.floor + limit
    {
      // The system clock holds where it is only while within the limit of where it held, both readings'
      // uncertainty counted, beyond what a time service may slew it by in the time: creep that adds up to the limit
      // begins the settle again, as a step does.
      let offset = system - track
      let movement = offset - settling.held
      let moved =
        abs(movement) + settling.heldUncertainty + reading.uncertainty + Self.roundingAllowance
        >= limit + drainRate * Self.seconds(monotonic - settling.heldAt)
      if step + uncertainty >= limit || step <= -limit || moved {
        let forward = step + uncertainty >= limit || (moved && movement > 0)
        if step + uncertainty >= limit {
          pending.append(event(.steppedForward, seconds: whole(step + uncertainty)))
        } else if forward {
          pending.append(
            event(.driftDetected, seconds: whole(movement + settling.heldUncertainty + reading.uncertainty)))
        }
        settling.begin(at: reading, offset: offset, forward: forward)
      }
      var settled = monotonic - settling.since >= settle
      if settled, agreement.map({ $0 != .agrees }) ?? false, !settling.vetoed {
        settling.vetoed = true
        pending.append(event(.stepVetoed, seconds: whole(system - max(track, highWater))))
      }
      // Once adopted, the bucket holds what it carried that the step did not take in, and what the clock moved
      // since it held, drained over the whole settle as an undo's is. What would fill it to the limit is caught, not
      // adopted: the settle begins again from here.
      let level = Self.drained(
        settling.carried + max(0, movement),
        by: drainRate * Self.seconds(monotonic - settling.timelineMonotonic))
      if settled, !settling.vetoed, level >= limit {
        pending.append(event(.driftDetected, seconds: whole(level)))
        settling.begin(at: reading, offset: offset, forward: true)
        settled = false
      }
      if !settled || settling.vetoed {
        condition = .unconfirmed(settling)
        highWater = max(track, highWater)
        noteChange(from: before, byExhaustedReading: byExhaustedReading)
        return highWater
      }
      drift = level
      adoptedFrom = mark
    } else if settlingStep == nil, step + uncertainty >= limit, system >= highWater + limit {
      // The floor is the mark as it stood, exact; the old timeline, which may raise it, is as uncertain as the
      // baseline.
      let floor = highWater
      highWater = max(highWater, timeline)
      condition = .unconfirmed(
        Settling(
          timeline: timeline, floor: floor, uncertainty: baselineUncertainty, at: reading, carried: drift))
      pending.append(event(.steppedForward, seconds: whole(step + uncertainty)))
      noteChange(from: before, byExhaustedReading: byExhaustedReading)
      return highWater
    } else {
      // The mark's advance beyond the monotonic clock's fills the bucket, which drains at the slew a time service
      // may apply; steps each under the limit that add up to it settle as one large step would. It takes each step
      // as measured, which may be short by up to the readings' uncertainty: counting that would fill it with every
      // reading that stalls. An undo is charged the same way: the mark has kept the old timeline's pace while the
      // step settled, so what the undo adopts beyond it is charged as a creeping step of that size, and creeping
      // steps between a step and its undo still add up. That charge is what the system clock ran ahead over the
      // whole settle, so the bucket drains over the whole settle too, from the reading that began it, as it would
      // have with the node `ok` all that time; that reading drained nothing past itself.
      let draining = settlingStep.map { Self.seconds(monotonic - $0.timelineMonotonic) } ?? elapsed
      let kept = Self.drained(drift, by: drainRate * draining)
      let level = kept + max(0, max(highWater, reached) - highWater - elapsed)
      // The reading that fills the bucket to the limit is not adopted, so the bucket keeps only what the mark has:
      // a clock turned back to the old timeline after it is then an undo charged nothing, not caught again.
      drift = level >= limit ? kept : level
      if level >= limit {
        highWater = max(highWater, timeline)
        condition = .unconfirmed(
          Settling(timeline: system - level, uncertainty: reading.uncertainty, at: reading, carried: 0))
        pending.append(event(.driftDetected, seconds: whole(level)))
        noteChange(from: before, byExhaustedReading: byExhaustedReading)
        return highWater
      }
    }
    highWater = max(highWater, reached)
    if let adoptedFrom { pending.append(event(.stepAdopted, seconds: difference(mark, adoptedFrom))) }
    condition = Self.standing(
      of: system, against: highWater, limit: backwardsLimit, wasBehind: condition == .behind)
    noteChange(from: before, byExhaustedReading: byExhaustedReading)
    return highWater
  }

  /// Takes the node's latest measure of its clock, at the monotonic clock's `monotonic`. A step vetoed settles again
  /// from a measure that agrees.
  mutating func observe(_ agreement: ClockAgreement, at monotonic: Duration) {
    self.agreement = agreement
    guard agreement == .agrees, case .unconfirmed(var settling) = condition, settling.vetoed else { return }
    settling.vetoed = false
    settling.since = monotonic
    condition = .unconfirmed(settling)
  }

  /// After a reset is stored: the mark is `highWater`, and the node is in quarantine.
  mutating func reset(to highWater: Int64) {
    self.highWater = TimeInterval(highWater)
    condition = Self.standing(of: last.system, against: self.highWater, limit: backwardsLimit)
    quarantined = true
    behindSince = nil
    noteBehind()
  }

  /// The event that ends the quarantine, to be stored before ``endQuarantine()``.
  var quarantineCompletion: ClockEvent {
    var ended = self
    ended.quarantined = false
    return event(.quarantineCompleted, from: .quarantined, to: ended.state)
  }

  mutating func endQuarantine() {
    quarantined = false
    noteRefusal(from: .quarantined)
  }

  /// A reset's event: from `behind` to quarantined, at the latest reading, lowering the mark to the system clock.
  var resetEvent: ClockEvent {
    ClockEvent(
      kind: .resetApplied, at: system, highWater: system, from: state, to: .quarantined, seconds: nil,
      replacedHighWater: mark)
  }

  private mutating func noteChange(from before: ClockState, byExhaustedReading: Bool) {
    let after = state
    guard after != before else { return }
    var changed = event(.stateChanged, from: before, to: after, seconds: status.behindSeconds)
    changed.byExhaustedReading = byExhaustedReading
    pending.append(changed)
    noteRefusal(from: before)
  }

  private func event(
    _ kind: ClockEvent.Kind, from: ClockState? = nil, to: ClockState? = nil, seconds: Int64? = nil
  ) -> ClockEvent {
    ClockEvent(
      kind: kind, at: system, highWater: mark, from: from, to: to, seconds: seconds, replacedHighWater: nil)
  }

  /// A node already `behind` leaves it only a second inside the limit, so a clock hovering at the limit does not
  /// flap between taking and refusing work.
  private static func standing(
    of system: TimeInterval, against highWater: TimeInterval, limit: Int64, wasBehind: Bool = false
  ) -> Condition {
    let behind = difference(whole(highWater), whole(system))
    if behind <= 0 { return .ok }
    return behind <= (wasBehind ? limit - 1 : limit) ? .holding : .behind
  }

  private static func drained(_ level: TimeInterval, by amount: TimeInterval) -> TimeInterval {
    max(0, level - amount)
  }

  private static func seconds(_ duration: Duration) -> TimeInterval {
    let (seconds, attoseconds) = duration.components
    return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
  }
}

/// Seconds floored as the freshness check floors its clock.
private func whole(_ seconds: TimeInterval) -> Int64 { wholeSeconds(Date(timeIntervalSince1970: seconds)) }

/// `a - b`, saturating instead of overflowing.
func difference(_ a: Int64, _ b: Int64) -> Int64 {
  let (result, overflow) = a.subtractingReportingOverflow(b)
  guard overflow else { return result }
  return a < b ? .min : .max
}
