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
  /// goes on at the monotonic clock's pace, and no new work is taken.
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
    /// ``ClockEvent/seconds`` is the size of the step.
    case steppedForward = "stepped_forward"
    /// A start found the system clock ahead of the stored mark by the backwards limit or more, with no boot
    /// clock to tell time that passed from a step; ``ClockEvent/seconds`` is how far ahead.
    case startUnconfirmed = "start_unconfirmed"
    /// A restore carried the mark of the database it replaced; ``ClockEvent/seconds`` is how far that raised the
    /// restored mark.
    case restored
    /// Forward steps, each smaller than the backwards limit, added up to it before they drained
    /// (docs/spec/time.md, "Creeping steps"); ``ClockEvent/seconds`` is how far the mark had crept.
    case driftDetected = "drift_detected"
    /// A forward step settled while the node's measure did not agree with its clock (docs/spec/time.md, "Limits"):
    /// it stays `unconfirmed`, and settles again from the next agreeing measure. ``ClockEvent/seconds`` is how far
    /// the system clock is ahead of the old timeline.
    case stepVetoed = "step_vetoed"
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
    /// mark when a step was seen, or, after creeping steps, the timeline without them.
    let floor: TimeInterval
    /// When the system clock last stepped, or the measure last came to agree after a veto; its time is adopted once
    /// it has held this long.
    var since: Duration
    /// Whether the settle ended while the measure did not agree, until it agrees again or the clock steps again.
    var vetoed = false

    init(timeline: TimeInterval, floor: TimeInterval? = nil, at monotonic: Duration) {
      timelineSystem = timeline
      timelineMonotonic = monotonic
      self.floor = floor ?? timeline
      since = monotonic
    }
  }

  struct Observation: Equatable {
    let system: TimeInterval
    let monotonic: Duration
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
  /// The drift bucket: seconds the mark has run ahead of the monotonic clock, less what has drained.
  private(set) var drift: TimeInterval
  /// The latest guarded time read, which no later reading goes below. The mark is its whole second.
  private(set) var highWater: TimeInterval
  private(set) var quarantined: Bool
  private var condition: Condition
  private var last: Observation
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
  /// reboot, when the time the start adopts counts into it instead.
  init(
    stored: StoredMark?, system: TimeInterval, boot: BootReading?, monotonic: Duration,
    settings: ClockGuardSettings
  ) {
    backwardsLimit = settings.backwardsLimitSeconds
    settle = .seconds(settings.stepSettleSeconds)
    drainRate = TimeInterval(settings.driftDrainPPM) / 1_000_000
    quarantined = stored?.quarantined ?? false
    last = Observation(system: system, monotonic: monotonic)
    pending = []
    guard let stored else {
      highWater = system
      drift = 0
      condition = .ok
      pending.append(event(.started, to: state))
      beginRefusals()
      return
    }
    let limit = TimeInterval(settings.backwardsLimitSeconds)
    let mark = TimeInterval(stored.highWater)
    let sinceWrite = Self.sinceWrite(of: stored, boot: boot)
    let carried = TimeInterval(stored.writtenAt.driftMilliseconds) / 1000
    let rate = drainRate
    let kept = sinceWrite.map { Self.drained(carried, by: rate * $0.stopped) } ?? carried
    var cause: (kind: ClockEvent.Kind, seconds: Int64)?
    if system >= mark + limit, let sinceWrite, system >= sinceWrite.expected + limit {
      highWater = max(sinceWrite.expected, mark)
      drift = kept
      condition = .unconfirmed(Settling(timeline: highWater, at: monotonic))
      cause = (.steppedForward, whole(system - sinceWrite.expected))
    } else if system >= mark + limit, sinceWrite == nil {
      // After a reboot, or with no boot clock, time that passed and a step look the same.
      highWater = mark
      drift = kept
      condition = .unconfirmed(Settling(timeline: mark, at: monotonic))
      cause = (.startUnconfirmed, whole(system - mark))
    } else {
      let adopted = max(mark, system)
      let level = kept + max(0, adopted - max(mark, sinceWrite?.expected ?? mark))
      drift = level
      if level >= limit {
        highWater = mark
        condition = .unconfirmed(Settling(timeline: system - level, at: monotonic))
        cause = (.driftDetected, whole(level))
      } else {
        highWater = adopted
        condition = Self.standing(of: system, against: adopted, limit: settings.backwardsLimitSeconds)
      }
    }
    pending.append(event(.started, to: state, seconds: difference(whole(system), stored.highWater)))
    if let cause { pending.append(event(cause.kind, seconds: cause.seconds)) }
    behindSince = Self.fellBehind(of: stored, sinceWrite: sinceWrite, at: monotonic, limit: backwardsLimit)
    noteBehind()
    beginRefusals()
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
    switch condition {
    case .ok: return .ok
    case .holding: return .holding
    case .behind: return .behind
    case .unconfirmed: return .unconfirmed
    }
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

  /// Guarded time at a reading of the system clock `system` and the monotonic clock `monotonic`: the system clock,
  /// never below an earlier reading, and kept on its old timeline while a forward step settles.
  mutating func observe(system: TimeInterval, monotonic: Duration) -> TimeInterval {
    defer { noteBehind() }
    let before = state
    let limit = TimeInterval(backwardsLimit)
    let elapsed = Self.seconds(monotonic - last.monotonic)
    let expected = last.system + elapsed
    let step = system - expected
    // While the measure disputes the clock, the mark keeps the monotonic clock's pace, and the clock's own path can
    // run ahead of it, until a step or the drift bucket catches up with it: that path's steps are steps, but the
    // old timeline is the mark's.
    let timeline = min(expected, highWater + elapsed)
    let reached = agreement == .disputes ? min(system, highWater + elapsed) : system
    last = Observation(system: system, monotonic: monotonic)
    if case .unconfirmed(var settling) = condition {
      let track = settling.timelineSystem + Self.seconds(monotonic - settling.timelineMonotonic)
      // Back inside the limit of the old timeline, the step is undone; otherwise it is adopted once settled.
      if system >= max(track, settling.floor) + limit {
        if abs(step) >= limit {
          settling.since = monotonic
          settling.vetoed = false
          if step >= limit { pending.append(event(.steppedForward, seconds: whole(step))) }
        }
        let settled = monotonic - settling.since >= settle
        if settled, agreement.map({ $0 != .agrees }) ?? false, !settling.vetoed {
          settling.vetoed = true
          pending.append(event(.stepVetoed, seconds: whole(system - max(track, highWater))))
        }
        if !settled || settling.vetoed {
          condition = .unconfirmed(settling)
          highWater = max(track, highWater)
          noteChange(from: before)
          return highWater
        }
        // Settled: the new time is adopted, and the bucket starts again. An undo leaves it as it was, so creeping
        // steps between a step and its undo still add up.
        drift = 0
      }
    } else if step >= limit, system >= highWater + limit {
      highWater = max(highWater, timeline)
      condition = .unconfirmed(Settling(timeline: timeline, floor: highWater, at: monotonic))
      pending.append(event(.steppedForward, seconds: whole(step)))
      noteChange(from: before)
      return highWater
    } else {
      // The mark's advance beyond the monotonic clock's fills the bucket, which drains at the slew a time service
      // may apply; steps each under the limit that add up to it settle as one large step would.
      let level =
        Self.drained(drift, by: drainRate * elapsed) + max(0, max(highWater, reached) - highWater - elapsed)
      drift = level
      if level >= limit {
        highWater = max(highWater, timeline)
        condition = .unconfirmed(Settling(timeline: system - level, at: monotonic))
        pending.append(event(.driftDetected, seconds: whole(level)))
        noteChange(from: before)
        return highWater
      }
    }
    highWater = max(highWater, reached)
    condition = Self.standing(
      of: system, against: highWater, limit: backwardsLimit, wasBehind: condition == .behind)
    noteChange(from: before)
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

  private mutating func noteChange(from before: ClockState) {
    let after = state
    guard after != before else { return }
    pending.append(event(.stateChanged, from: before, to: after, seconds: status.behindSeconds))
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
