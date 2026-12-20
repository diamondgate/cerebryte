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
  /// The system clock stepped forward by more than the backwards limit and has not yet settled: the old timeline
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

/// One entry of the guard's event log, as `clock_events` stores it.
public struct ClockEvent: Equatable, Sendable {
  public enum Kind: String, Sendable, CaseIterable {
    /// The guard started; ``ClockEvent/seconds`` is the system clock less the stored mark, nil with no mark stored.
    case started
    /// ``ClockEvent/seconds`` is how far the system clock is behind the mark.
    case stateChanged = "state_changed"
    /// ``ClockEvent/seconds`` is the size of the step.
    case steppedForward = "stepped_forward"
    /// A start found the system clock ahead of the stored mark by more than the backwards limit, with no boot
    /// clock to tell time that passed from a step; ``ClockEvent/seconds`` is how far ahead.
    case startUnconfirmed = "start_unconfirmed"
    /// A restore carried the mark of the database it replaced; ``ClockEvent/seconds`` is how far that raised the
    /// restored mark.
    case restored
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
    /// When the system clock last stepped; its time is adopted once it has held this long.
    var since: Duration
  }

  private struct Observation {
    let system: TimeInterval
    let monotonic: Duration
  }

  private let backwardsLimit: Int64
  private let settle: Duration
  /// The latest guarded time read, which no later reading goes below. The mark is its whole second.
  private(set) var highWater: TimeInterval
  private(set) var quarantined: Bool
  private var condition: Condition
  private var last: Observation
  /// Events not yet written, oldest first.
  var pending: [ClockEvent]

  /// A start whose system clock is further ahead of the stored mark than the backwards limit begins `unconfirmed`,
  /// unless the boot clock shows, within one boot, that the time passed while the node was stopped.
  init(
    stored: StoredMark?, system: TimeInterval, boot: BootReading?, monotonic: Duration,
    settings: ClockGuardSettings
  ) {
    backwardsLimit = settings.backwardsLimitSeconds
    settle = .seconds(settings.stepSettleSeconds)
    quarantined = stored?.quarantined ?? false
    last = Observation(system: system, monotonic: monotonic)
    pending = []
    let limit = settings.backwardsLimitSeconds
    let ahead = stored.flatMap { Self.aheadAtStart(of: $0, system: system, boot: boot, limit: limit) }
    if let ahead {
      highWater = ahead.timeline
      condition = .unconfirmed(
        Settling(timelineSystem: ahead.timeline, timelineMonotonic: monotonic, since: monotonic))
    } else {
      highWater = max(stored.map { TimeInterval($0.highWater) } ?? system, system)
      condition = Self.standing(of: system, against: highWater, limit: backwardsLimit)
    }
    let gap = stored.map { difference(whole(system), $0.highWater) }
    pending.append(event(.started, to: state, seconds: gap))
    if let ahead { pending.append(event(ahead.kind, seconds: ahead.seconds)) }
  }

  /// Where the old timeline stands at a start that begins `unconfirmed`, and the event that says why.
  private struct StartAhead {
    let timeline: TimeInterval
    let kind: ClockEvent.Kind
    let seconds: Int64
  }

  private static func aheadAtStart(
    of stored: StoredMark, system: TimeInterval, boot: BootReading?, limit: Int64
  ) -> StartAhead? {
    let mark = TimeInterval(stored.highWater)
    let limit = TimeInterval(limit)
    guard system > mark + limit else { return nil }
    guard let boot, let then = stored.writtenAt.boot, boot.bootID == then.bootID, boot.elapsed >= then.elapsed
    else {
      // After a reboot, or with no boot clock, time that passed and a step look the same.
      return StartAhead(timeline: mark, kind: .startUnconfirmed, seconds: whole(system - mark))
    }
    let expected =
      TimeInterval(stored.writtenAt.systemMilliseconds) / 1000 + seconds(boot.elapsed - then.elapsed)
    guard system > expected + limit else { return nil }
    return StartAhead(timeline: max(expected, mark), kind: .steppedForward, seconds: whole(system - expected))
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
    let before = state
    let limit = TimeInterval(backwardsLimit)
    let expected = last.system + Self.seconds(monotonic - last.monotonic)
    let step = system - expected
    last = Observation(system: system, monotonic: monotonic)
    if case .unconfirmed(var settling) = condition {
      let timeline = max(
        settling.timelineSystem + Self.seconds(monotonic - settling.timelineMonotonic), highWater)
      // Back within the limit of the old timeline, the step is undone; otherwise it is adopted once settled.
      if system > timeline + limit {
        if abs(step) > limit {
          settling.since = monotonic
          if step > limit { pending.append(event(.steppedForward, seconds: whole(step))) }
        }
        if monotonic - settling.since < settle {
          condition = .unconfirmed(settling)
          highWater = timeline
          noteChange(from: before)
          return highWater
        }
      }
    } else if step > limit, system > highWater + limit {
      highWater = max(highWater, expected)
      condition = .unconfirmed(
        Settling(timelineSystem: expected, timelineMonotonic: monotonic, since: monotonic))
      pending.append(event(.steppedForward, seconds: whole(step)))
      noteChange(from: before)
      return highWater
    }
    highWater = max(highWater, system)
    condition = Self.standing(
      of: system, against: highWater, limit: backwardsLimit, wasBehind: condition == .behind)
    noteChange(from: before)
    return highWater
  }

  /// After a reset is stored: the mark is `highWater`, and the node is in quarantine.
  mutating func reset(to highWater: Int64) {
    self.highWater = TimeInterval(highWater)
    condition = Self.standing(of: last.system, against: self.highWater, limit: backwardsLimit)
    quarantined = true
  }

  /// The event that ends the quarantine, to be stored before ``endQuarantine()``.
  var quarantineCompletion: ClockEvent {
    var ended = self
    ended.quarantined = false
    return event(.quarantineCompleted, from: .quarantined, to: ended.state)
  }

  mutating func endQuarantine() { quarantined = false }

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
