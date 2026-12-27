import CerebryteProtocol
import Foundation
import Synchronization

/// The guard's limits (docs/spec/time.md, "Settings"), each with a range under the compiled 120 s clock tolerance.
public struct ClockGuardSettings: Equatable, Sendable {
  /// A setting's name, as the processes and the log write it, and its range.
  public struct Setting: Sendable {
    public let name: String
    public let range: ClosedRange<Int64>
    public let keyPath: WritableKeyPath<ClockGuardSettings, Int64> & Sendable
  }

  /// Seconds the system clock may be behind the mark before work is refused; a forward step this large or larger
  /// settles before it is adopted.
  public var backwardsLimitSeconds: Int64 = 5
  /// Seconds a forward step beyond the backwards limit must hold before its time is adopted.
  public var stepSettleSeconds: Int64 = 120
  /// Parts per million of monotonic time by which the mark may run ahead of the monotonic clock without counting
  /// toward a creeping step. 500 by default, the kernel's limit on an NTP frequency correction.
  public var driftDrainPPM: Int64 = 500
  /// Milliseconds the monotonic clock may move across a read of the system clock for the two to count as one sample;
  /// a sample further apart is taken again (docs/spec/time.md, "One sample"). Each sample within it is off by at most
  /// half of it, so its range, up to a quarter of the least backwards limit, keeps two such samples from showing a
  /// step, each one's uncertainty counted.
  public var readSpreadMilliseconds: Int64 = 10

  public init() {}

  public static let defaults = ClockGuardSettings()

  /// Each setting's name, its value here and its default, in the order of ``settings``.
  public var values: [(name: String, value: Int64, standard: Int64)] {
    Self.settings.map { ($0.name, self[keyPath: $0.keyPath], Self.defaults[keyPath: $0.keyPath]) }
  }

  public static let backwardsLimitRange: ClosedRange<Int64> = 1...60

  public static let settings: [Setting] = [
    Setting(
      name: "clock_backwards_limit_seconds", range: backwardsLimitRange, keyPath: \.backwardsLimitSeconds),
    Setting(name: "clock_step_settle_seconds", range: 30...3_600, keyPath: \.stepSettleSeconds),
    Setting(name: "clock_drift_drain_ppm", range: 100...1_000, keyPath: \.driftDrainPPM),
    Setting(name: "clock_read_spread_milliseconds", range: 1...250, keyPath: \.readSpreadMilliseconds),
  ]

  /// A setting outside its range.
  public struct OutOfRange: Error, Equatable, CustomStringConvertible {
    public let name: String
    public let value: Int64
    public let range: ClosedRange<Int64>

    public var description: String {
      "\(name) is \(value); it must be from \(range.lowerBound) to \(range.upperBound)"
    }
  }

  /// Refuses the first setting outside its range.
  public func validate() throws(OutOfRange) {
    for setting in Self.settings where !setting.range.contains(self[keyPath: setting.keyPath]) {
      throw OutOfRange(name: setting.name, value: self[keyPath: setting.keyPath], range: setting.range)
    }
  }
}

/// A `clock-reset` whose signature and signers have been verified against the roster: an authority's statement
/// that `nodeID`'s mark `replacesHighWater` is wrong (docs/spec/time.md, "Reset"). Made only from what
/// ``ClockResetVerifier`` verified, so nothing applies a reset that skipped verification.
public struct ClockReset: Sendable {
  public let object: SignedObject
  public let nodeID: String
  public let replacesHighWater: Int64

  public init(_ verified: VerifiedClockReset) {
    object = verified.object
    nodeID = verified.body.nodeID
    replacesHighWater = verified.body.replacesHighWater
  }
}

/// Why a reset was not applied. Raw values are stable and suitable as metric labels.
public enum ClockResetRefusal: String, Error, Equatable, Sendable, CaseIterable {
  /// It names another node.
  case otherNode = "other_node"
  /// It replaces a mark this node does not hold: another, or one a reset already replaced.
  case markMismatch = "mark_mismatch"
  /// Its `issued_at` is further ahead of this node's system clock than the agreement limit: the authority's clock
  /// and the node's disagree.
  case clockDisagrees = "clock_disagrees"
  /// This node's system clock is past its expiry.
  case expired
  /// The node is not `behind`.
  case notBehind = "not_behind"
  /// Within this boot, the node's system clock has gone back against its monotonic clock since the node fell
  /// behind: set back, as a reset never delivered and replayed needs it to be.
  case clockSetBack = "clock_set_back"
  /// The node has a quarantine to complete from an earlier reset.
  case quarantinePending = "quarantine_pending"
  /// This reset, the same bytes, was applied before.
  case alreadyApplied = "already_applied"
  /// It could not be recorded; nothing changed.
  case storeUnavailable = "store_unavailable"
}

/// The clock every verifier, the replay store and all time-driven work judge time by: the system clock, never
/// earlier than this node's mark. Signing and measuring use ``RawClock``. It is no ``SigningClock``.
public struct GuardedClock: VerifyingClock {
  private let clockGuard: ClockGuard

  init(_ clockGuard: ClockGuard) { self.clockGuard = clockGuard }

  public func now() -> Date { clockGuard.now() }
}

/// The system clock the guard reads, for what the node signs and measures: an object says what the signer's clock
/// reads. It is no ``VerifyingClock``.
public struct RawClock: SigningClock {
  private let system: any WallClock

  init(_ system: any WallClock) { self.system = system }

  public func now() -> Date { system.now() }
}

/// What the guard's readings of its clocks met since they were last taken (docs/spec/time.md, "One sample"), for the
/// node to log and count.
public struct ClockReads: Equatable, Sendable {
  /// Samples taken again because the monotonic clock moved further than the spread limit across the one before.
  public var retries: Int
  /// Readings whose every sample was further apart than the limit, each of which left the node `unconfirmed`.
  public var exhausted: Int
  /// The widest spread of the samples those readings used; nil when there were none.
  public var widestExhaustedSpread: Duration?

  public init(retries: Int = 0, exhausted: Int = 0, widestExhaustedSpread: Duration? = nil) {
    self.retries = retries
    self.exhausted = exhausted
    self.widestExhaustedSpread = widestExhaustedSpread
  }

  /// Notes a reading that ran out of tries and used a sample `spread` apart.
  mutating func noteExhausted(spread: Duration) {
    exhausted += 1
    widestExhaustedSpread = max(widestExhaustedSpread ?? spread, spread)
  }
}

/// The raw clock read at the start of a span the monotonic clock measures, with the monotonic clock read just
/// before it, so the span is never measured short (docs/spec/time.md, "Measurement").
package struct RawReading: Sendable {
  /// Raw time at the reading, which a request can be signed at.
  package let instant: SigningInstant
  /// The monotonic clock at the reading.
  package let elapsed: Duration

  /// - Parameter elapsed: the monotonic clock, read just before `instant`.
  package init(instant: SigningInstant, elapsed: Duration) {
    self.instant = instant
    self.elapsed = elapsed
  }

  /// Raw time at the reading, in whole Unix milliseconds.
  package var milliseconds: Int64 { wholeMilliseconds(instant.date) }

  /// Raw time at the reading plus what the monotonic clock measured since, to its reading `later`, in whole Unix
  /// milliseconds: a step of the system clock since does not move it.
  package func milliseconds(at later: Duration) -> Int64 {
    // The span is added in milliseconds to the reading's fraction of a second, not in seconds to its date, whose
    // precision at the present is coarser than a span's.
    let since = later - elapsed
    let sinceMilliseconds =
      Double(since.components.seconds) * 1_000 + Double(since.components.attoseconds) / 1e15
    let seconds = wholeSeconds(instant.date)
    let fraction = (instant.date.timeIntervalSince1970 - Double(seconds)) * 1_000
    let added = (fraction + sinceMilliseconds).rounded(.down)
    let start = milliseconds
    guard abs(added) < 1e15, start > Int64.min / 2, start < Int64.max / 2 else { return start }
    return seconds * 1_000 + Int64(added)
  }
}

/// Keeps a node's time from running backwards (docs/spec/time.md): guarded time is `max(system clock, mark)`, the
/// mark is persisted in the node's state database, and the guard's state says whether the node takes new work.
///
/// Reading guarded time never touches the database, so it is safe inside a database call. The mark and the event
/// log are written by ``checkpoint()``, which the node calls with its periodic work, and by ``flush()`` at shutdown.
public final class ClockGuard: Sendable {
  /// How often the coordinator writes an advancing mark: with its sweep.
  public static let coordinatorMarkWriteInterval: Duration = .seconds(5)
  /// How often a worker writes an advancing mark: with its heartbeat.
  public static let workerMarkWriteInterval: Duration = .seconds(15)
  /// The samples one reading takes at most before it runs out of tries (docs/spec/time.md, "One sample").
  public static let readTries = 4

  private struct Held {
    var reckoning: ClockReckoning
    /// The mark as last written, nil before the first write.
    var writtenHighWater: Int64?
    /// When the mark was last written, on the monotonic clock.
    var writtenAt: Duration?
    /// The latest reset applied.
    var latestReset: LatestReset?
    /// What the readings met since ``takeReads()`` last took it.
    var reads: ClockReads
  }

  /// The system clock read between two reads of the monotonic clock, taken as read at their midpoint, with the boot
  /// clock read between them too.
  private struct Sample {
    let system: TimeInterval
    let monotonic: Duration
    /// How far the monotonic clock moved across the reads.
    let spread: Duration
    /// The boot clock, read after the system clock; and before it, for a sample that judges a start.
    let boot: BootReading?
    let startBoot: BootReading?
  }

  /// What one write stores.
  private struct Write: Sendable {
    let events: [ClockEvent]
    let highWater: Int64
    let reading: MarkReading
    let monotonic: Duration
  }

  /// The settings it was made with, validated.
  public let settings: ClockGuardSettings
  private let store: ClockMarkStore
  private let system: any WallClock
  private let boot: any BootClock
  /// Time on the monotonic clock since the guard was made.
  private let monotonic: @Sendable () -> Duration
  private let markWriteInterval: Duration
  private let held: Mutex<Held>
  /// Serializes writes, so each event is written once and in order. Readings never take it.
  private let writing = Mutex(())

  /// Loads the stored mark. A node whose system clock is behind it starts all the same, in `holding` or `behind`.
  ///
  /// - Parameter monotonic: the clock that catches forward steps. It never steps and counts time asleep: on Darwin
  ///   it reads `CLOCK_MONOTONIC_RAW`; on Linux, `CLOCK_BOOTTIME`, which the time service's frequency corrections
  ///   (`adjtimex`) speed up or slow down slightly, never by a step.
  /// - Parameter markWriteInterval: ``coordinatorMarkWriteInterval`` or ``workerMarkWriteInterval``.
  public convenience init(
    store: ClockMarkStore, system: any WallClock, monotonic: ContinuousClock,
    settings: ClockGuardSettings = .defaults, markWriteInterval: Duration
  ) throws {
    try self.init(
      store: store, system: system, monotonic: monotonic, boot: SystemBootClock(), settings: settings,
      markWriteInterval: markWriteInterval)
  }

  /// Any monotonic and boot clock, for tests that move them by hand.
  convenience init<Monotonic: Clock<Duration>>(
    store: ClockMarkStore, system: any WallClock, monotonic: Monotonic, boot: any BootClock,
    settings: ClockGuardSettings = .defaults, markWriteInterval: Duration
  ) throws {
    let start = monotonic.now
    try self.init(
      store: store, system: system, elapsed: { start.duration(to: monotonic.now) }, boot: boot,
      settings: settings, markWriteInterval: markWriteInterval)
  }

  /// A guard whose monotonic and boot clocks follow the system clock forward and stand still while it is behind
  /// the furthest it has read, for tests that move one wall clock by hand and mean each move forward as time
  /// passing: no move forward is a step, a restart is within one boot, and a move back is guarded as any is.
  @_spi(Testing) public convenience init(
    store: ClockMarkStore, followingSystem system: any WallClock, settings: ClockGuardSettings = .defaults,
    markWriteInterval: Duration
  ) throws {
    let furthest = Mutex(system.now().timeIntervalSince1970)
    let start = furthest.withLock { $0 }
    let elapsed: @Sendable () -> Duration = {
      let now = system.now().timeIntervalSince1970
      let reached = furthest.withLock { furthest in
        furthest = max(furthest, now)
        return furthest
      }
      return .seconds(reached - start)
    }
    try self.init(
      store: store, system: system, elapsed: elapsed,
      boot: FollowingBootClock(elapsed: { .seconds(start) + elapsed() }), settings: settings,
      markWriteInterval: markWriteInterval)
  }

  private init(
    store: ClockMarkStore, system: any WallClock, elapsed: @escaping @Sendable () -> Duration,
    boot: any BootClock, settings: ClockGuardSettings, markWriteInterval: Duration
  ) throws {
    try settings.validate()
    let stored = try store.load()
    let latestReset = try store.latestAppliedReset()
    self.settings = settings
    self.store = store
    self.system = system
    self.boot = boot
    self.monotonic = elapsed
    self.markWriteInterval = markWriteInterval
    var reads = ClockReads()
    let first = Self.sample(
      system: system, monotonic: elapsed, boot: boot, judgingStart: true,
      spreadLimit: .milliseconds(settings.readSpreadMilliseconds), noting: &reads)
    held = Mutex(
      Held(
        reckoning: ClockReckoning(stored: stored, reading: first, settings: settings),
        writtenHighWater: stored?.highWater, writtenAt: nil, latestReset: latestReset, reads: reads))
  }

  /// Guarded time, for every verifier and all time-driven work.
  public var clock: GuardedClock { GuardedClock(self) }

  /// Raw time, the system clock the guard reads, for what the node signs and measures: an object says what the
  /// signer's clock reads.
  public var rawClock: RawClock { RawClock(system) }

  /// Time on the monotonic clock since the guard was made, for how long ago something in this process happened:
  /// neither guarded time, which stands at the mark while the system clock is behind it, nor raw time, which can go
  /// back, measures that.
  public var elapsed: Duration { monotonic() }

  /// The monotonic clock, then raw time: the start of a span to measure.
  package func rawReading() -> RawReading {
    let elapsed = monotonic()
    return RawReading(instant: SigningInstant(rawClock), elapsed: elapsed)
  }

  public var status: ClockStatus {
    held.withLock { held in
      _ = observe(&held)
      return held.reckoning.status
    }
  }

  /// Takes the node's latest measure of its clock against a reference, its limit applied (docs/spec/time.md,
  /// "Limits"). Once fed one, the guard adopts a settled forward step only while the measure agrees, vetoing it
  /// otherwise, and while the measure disputes the clock, guarded time keeps the monotonic clock's pace. A worker
  /// feeds its guard from the start; the coordinator, with nothing to measure against, never does.
  public func observeAgreement(_ agreement: ClockAgreement) {
    held.withLock { held in
      _ = observe(&held)
      held.reckoning.observe(agreement, at: monotonic())
    }
  }

  /// The measure last fed to ``observeAgreement(_:)``; nil for a guard never fed one.
  public var agreement: ClockAgreement? { held.withLock { $0.reckoning.agreement } }

  /// The content hash of the latest reset applied to this node's mark, nil before any: what its heartbeats report, so
  /// that the coordinator knows a heartbeat older than its last was signed after the reset.
  public var appliedReset: Data? { latestReset?.hash }

  /// The latest reset applied to this node's mark, nil before any: its hash, and how far it lowered the mark, by
  /// which the coordinator's quarantine moves back the starts it stamped ahead (docs/spec/time.md, "Quarantine").
  public var latestReset: LatestReset? { held.withLock { $0.latestReset } }

  /// How long the state has refused new work, as of a reading now.
  public var refusals: ClockRefusals {
    held.withLock { held in
      _ = observe(&held)
      return held.reckoning.refusals
    }
  }

  func now() -> Date { Date(timeIntervalSince1970: held.withLock { observe(&$0).guarded }) }

  /// What the readings met since this was last called: samples taken again, and readings that used a sample
  /// further apart than the limit. The node logs and counts them as it writes the mark.
  public func takeReads() -> ClockReads {
    held.withLock { held in
      defer { held.reads = ClockReads() }
      return held.reads
    }
  }

  /// Writes the pending events, and the mark if it has advanced and the write interval has passed since the last
  /// write. Returns the events written.
  @discardableResult
  public func checkpoint() throws -> [ClockEvent] { try write(ignoringInterval: false) }

  /// ``checkpoint()`` whatever the interval, for shutdown.
  @discardableResult
  public func flush() throws -> [ClockEvent] { try write(ignoringInterval: true) }

  /// Applies a verified reset (docs/spec/time.md, "Reset"): only for this node, replacing the mark it holds, issued
  /// no more than `agreementLimit` ahead of its system clock, never wider than the backwards limit, not yet expired
  /// by that clock, and only while `behind`. The mark is lowered to the system clock and the node is quarantined
  /// until ``completeQuarantine()``. Returns the events written, the reset's last.
  @discardableResult
  public func applyReset(
    _ reset: ClockReset, nodeID: String, agreementLimit: Duration
  ) throws(ClockResetRefusal) -> [ClockEvent] {
    try writing.withLock { _ throws(ClockResetRefusal) -> [ClockEvent] in
      let (applied, events, written) = try held.withLock {
        held throws(ClockResetRefusal) -> (AppliedReset, [ClockEvent], MarkReading) in
        _ = observe(&held)
        let reckoning = held.reckoning
        guard reset.nodeID == nodeID else { throw .otherNode }
        guard !reckoning.quarantined else { throw .quarantinePending }
        guard reset.replacesHighWater == reckoning.mark else { throw .markMismatch }
        // Never wider than the backwards limit, whatever the caller asks.
        let limit = min(agreementLimit, Duration.seconds(reckoning.backwardsLimit))
        guard Self.isNotAhead(reset.object.header.issuedAt, of: reckoning.system, by: limit) else {
          throw .clockDisagrees
        }
        guard reckoning.system <= reset.object.header.expiresAt else { throw .expired }
        guard reckoning.state == .behind else { throw .notBehind }
        guard !reckoning.setBackSinceBehind else { throw .clockSetBack }
        let events = reckoning.pending
        held.reckoning.pending = []
        let applied = AppliedReset(
          event: reckoning.resetEvent, replacedHighWater: reckoning.mark, object: reset.object.encoded,
          hash: reset.object.contentHash)
        return (applied, events, reading(of: reckoning, fromFallingBehind: false))
      }
      do {
        try store.applyReset(applied, after: events, at: written)
      } catch {
        held.withLock { $0.reckoning.pending.insert(contentsOf: events, at: 0) }
        throw error is ResetAlreadyApplied
          ? ClockResetRefusal.alreadyApplied : ClockResetRefusal.storeUnavailable
      }
      let now = monotonic()
      held.withLock { held in
        held.reckoning.reset(to: applied.event.highWater)
        held.writtenHighWater = applied.event.highWater
        held.writtenAt = now
        held.latestReset = LatestReset(
          hash: applied.hash, lowered: difference(applied.replacedHighWater, applied.event.highWater),
          appliedAt: applied.event.at)
      }
      return events + [applied.event]
    }
  }

  /// Ends the quarantine a reset began, once the node has carried it out. Does nothing when there is none, so an
  /// interrupted quarantine can be carried out and completed again. Returns the events written, the completion
  /// last; none when there was no quarantine.
  @discardableResult
  public func completeQuarantine() throws -> [ClockEvent] {
    try writing.withLock { _ -> [ClockEvent] in
      let write = held.withLock { held -> Write? in
        let now = observe(&held).monotonic
        guard held.reckoning.quarantined else { return nil }
        let events = held.reckoning.pending
        held.reckoning.pending = []
        return Write(
          events: events + [held.reckoning.quarantineCompletion], highWater: held.reckoning.mark,
          reading: reading(of: held.reckoning), monotonic: now)
      }
      guard let write else { return [] }
      do {
        try store.completeQuarantine(write.events, raisingMarkTo: write.highWater, at: write.reading)
      } catch {
        held.withLock { $0.reckoning.pending.insert(contentsOf: write.events.dropLast(), at: 0) }
        throw error
      }
      held.withLock { held in
        held.reckoning.endQuarantine()
        held.writtenHighWater = max(held.writtenHighWater ?? write.highWater, write.highWater)
        held.writtenAt = write.monotonic
      }
      return write.events
    }
  }

  private func write(ignoringInterval: Bool) throws -> [ClockEvent] {
    try writing.withLock { _ in
      let due = held.withLock { held -> Write? in
        let now = observe(&held).monotonic
        let mark = held.reckoning.mark
        let advanced = held.writtenHighWater.map { mark > $0 } ?? true
        let intervalPassed = ignoringInterval || held.writtenAt.map { now - $0 >= markWriteInterval } ?? true
        guard !held.reckoning.pending.isEmpty || (advanced && intervalPassed) else { return nil }
        let events = held.reckoning.pending
        held.reckoning.pending = []
        return Write(
          events: events, highWater: mark, reading: reading(of: held.reckoning), monotonic: now)
      }
      guard let due else { return [] }
      do {
        try store.record(due.events, raisingMarkTo: due.highWater, at: due.reading)
      } catch {
        held.withLock { $0.reckoning.pending.insert(contentsOf: due.events, at: 0) }
        throw error
      }
      held.withLock { held in
        held.writtenHighWater = max(held.writtenHighWater ?? due.highWater, due.highWater)
        held.writtenAt = due.monotonic
      }
      return due.events
    }
  }

  /// What a write stores beside the mark: the time the node trusts at the latest reading within the spread limit,
  /// with the boot clock read in that same sample, so a reading that ran out of tries, which can hold a step, is
  /// never written; while a start awaits such a reading, the clocks written with the stored mark. While a step
  /// settles that is the old timeline, not the stepped system clock, so a restart within the boot sees the step
  /// again rather than taking the stepped time as time that passed.
  ///
  /// While the node's count of a set back goes on, from when it fell behind for as long as that mark stands, unless
  /// `fromFallingBehind` is false, it is the system and boot clocks when it fell behind instead, so a restart within
  /// the boot still sees a set back since then. A restart takes that as the time the mark was written, and drains
  /// the drift bucket by the boot time since, so the bucket is written with what that drains added back.
  private func reading(of reckoning: ClockReckoning, fromFallingBehind: Bool = true) -> MarkReading {
    if let carried = reckoning.carriedReading { return carried }
    let latest = reckoning.latest
    if fromFallingBehind, let since = reckoning.behindSince?.clocks, let now = latest.boot {
      let sinceBehind = latest.monotonic - since.monotonic
      let then = now.elapsed - sinceBehind
      if then >= .zero {
        let drained =
          TimeInterval(settings.driftDrainPPM) / 1_000_000 * TimeInterval(milliseconds(sinceBehind)) / 1000
        return MarkReading(
          system: since.system, boot: BootReading(bootID: now.bootID, elapsed: then),
          drift: reckoning.drift + drained)
      }
    }
    // While a step settles, the old timeline less its uncertainty, which a start measures from exactly. The bucket,
    // under the limit, is rounded up to the millisecond, but never to the limit.
    let trusted = reckoning.highWater - (reckoning.settlingUncertainty ?? 0)
    let bucket = min(reckoning.drift, TimeInterval(reckoning.backwardsLimit) - ClockReckoning.bucketMargin)
    return MarkReading(system: min(latest.system, trusted), boot: latest.boot, drift: bucket)
  }

  /// Takes one sample of the clocks and observes it; returns guarded time and the sample's monotonic time. A guard
  /// that awaits its start's judging reads the boot clock before the system clock too.
  private func observe(_ held: inout Held) -> (guarded: TimeInterval, monotonic: Duration) {
    let reading = Self.sample(
      system: system, monotonic: monotonic, boot: boot, judgingStart: held.reckoning.awaitsStart,
      spreadLimit: .milliseconds(settings.readSpreadMilliseconds), noting: &held.reads)
    return (held.reckoning.observe(reading), reading.monotonic)
  }

  /// One sample of the system clock against the monotonic clock (docs/spec/time.md, "One sample"): the monotonic
  /// clock, the system clock, then the monotonic clock again. A stall between the reads, such as the process being
  /// descheduled, would otherwise be taken for a step of the system clock, so a sample whose monotonic reads are
  /// further apart than `spreadLimit` is taken again, up to ``readTries`` samples in all. Past that the tightest is
  /// used, marked exhausted: it judges nothing, and the node is `unconfirmed` until a reading within the limit.
  ///
  /// The boot clock is read inside each sample, after the system clock, so a write pairs the two clocks of one
  /// sample, and a stall before the boot clock's read is caught as one in the sample is; what is left of one within
  /// the limit only puts the boot clock later, so the next start in the boot measures from later and sees a step as
  /// larger, never smaller. A sample that judges a start reads it before the system clock too, for the same reason.
  private static func sample(
    system: any WallClock, monotonic: () -> Duration, boot: any BootClock, judgingStart: Bool,
    spreadLimit: Duration, noting reads: inout ClockReads
  ) -> ClockReckoning.Reading {
    func take() -> Sample {
      let before = monotonic()
      let startBoot = judgingStart ? boot.now() : nil
      let time = system.now().timeIntervalSince1970
      let bootAfter = boot.now()
      let spread = monotonic() - before
      return Sample(
        system: time, monotonic: before + spread / 2, spread: spread, boot: bootAfter, startBoot: startBoot)
    }
    var tightest = take()
    for _ in 1..<readTries where tightest.spread > spreadLimit {
      reads.retries += 1
      let next = take()
      if next.spread < tightest.spread { tightest = next }
    }
    let exhausted = tightest.spread > spreadLimit
    if exhausted { reads.noteExhausted(spread: tightest.spread) }
    return ClockReckoning.Reading(
      system: tightest.system, monotonic: tightest.monotonic, spread: tightest.spread, boot: tightest.boot,
      startBoot: tightest.startBoot, exhausted: exhausted)
  }

  /// Whether `issuedAt` is at most `limit` ahead of the system clock `system`, in whole seconds, `limit` rounded
  /// down. A header's `issued_at` is a whole second, rounded down, so no finer comparison is possible: a reset
  /// signed up to, but not a full, second further ahead than `limit` passes, and one refused is certainly further
  /// than `limit` rounded down: with 1 500 ms, one 1.2 s ahead can be refused. Only this side is bounded: a reset
  /// reaches a node some time after it was signed, by a heartbeat reply or by hand, and how late it may be is bounded
  /// by its lifetime.
  private static func isNotAhead(_ issuedAt: Int64, of system: Int64, by limit: Duration) -> Bool {
    let (ahead, overflow) = issuedAt.subtractingReportingOverflow(system)
    return overflow ? issuedAt < system : ahead <= max(0, limit.components.seconds)
  }
}
