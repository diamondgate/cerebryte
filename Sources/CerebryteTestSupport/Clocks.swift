import CerebryteProtocol
import Foundation
import Synchronization

/// A wall clock the test moves by hand. It is either kind of clock, so a test can build a verifier or a signer on
/// it.
public final class ManualClock: VerifyingClock, SigningClock {
  private let seconds: Mutex<TimeInterval>

  public init(_ seconds: Int64) { self.seconds = Mutex(TimeInterval(seconds)) }

  public func now() -> Date { Date(timeIntervalSince1970: seconds.withLock { $0 }) }

  public var unixSeconds: Int64 { Int64(seconds.withLock { $0 }.rounded(.down)) }

  public func advance(by delta: TimeInterval) { seconds.withLock { $0 += delta } }

  public func advance(by duration: Duration) {
    let (seconds, attoseconds) = duration.components
    advance(by: TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18)
  }
}

/// A wall clock whose reads a test can stall, as a process descheduled while it reads its clocks is: an armed read
/// lets its stall pass, by `passing`, on every clock the test moves, after it reads ``clock`` or before.
public final class StallingClock: WallClock {
  /// Where in a read its stall passes.
  public enum Point: Sendable {
    /// Before the read, so the time it returns is after the stall.
    case beforeReading
    /// After the read, so the time it returns is before the stall.
    case afterReading
  }

  public let clock: ManualClock
  private let passing: @Sendable (Duration) -> Void
  private let armed = Mutex<[(stall: Duration, point: Point)]>([])

  /// - Parameter passing: lets a stall pass on every clock the test moves, ``clock`` among them.
  public init(_ clock: ManualClock, passing: @escaping @Sendable (Duration) -> Void) {
    self.clock = clock
    self.passing = passing
  }

  /// Arms the next reads, one stall each, in order.
  public func stall(_ stalls: [Duration], _ point: Point) {
    armed.withLock { $0.append(contentsOf: stalls.map { ($0, point) }) }
  }

  /// The reads armed and not yet made.
  public var armedReads: Int { armed.withLock { $0.count } }

  public func now() -> Date {
    let next = armed.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    if let next, next.point == .beforeReading { passing(next.stall) }
    let now = clock.now()
    if let next, next.point == .afterReading { passing(next.stall) }
    return now
  }
}

/// A clock whose sleepers wake only when the test advances it, so waits take no real time.
public final class ManualSleepClock: Clock {
  public struct Instant: InstantProtocol {
    public var offset: Duration

    public func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
    public func duration(to other: Instant) -> Duration { other.offset - offset }
    public static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
  }

  private struct Sleeper {
    let deadline: Instant
    let continuation: CheckedContinuation<Void, any Error>
  }

  private struct State {
    var now = Instant(offset: .zero)
    var sleepers: [UUID: Sleeper] = [:]
  }

  private let state = Mutex(State())

  public init() {}

  public var now: Instant { state.withLock { $0.now } }
  public var minimumResolution: Duration { .zero }

  /// Tasks currently sleeping on this clock.
  public var sleeperCount: Int { state.withLock { $0.sleepers.count } }

  public func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let immediate: Result<Void, any Error>? = state.withLock { state in
          if Task.isCancelled { return .failure(CancellationError()) }
          if deadline <= state.now { return .success(()) }
          state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
          return nil
        }
        if let immediate { continuation.resume(with: immediate) }
      }
    } onCancel: {
      state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(
        throwing: CancellationError())
    }
  }

  public func advance(by duration: Duration) {
    let due = state.withLock { state in
      state.now = state.now.advanced(by: duration)
      let now = state.now
      let due = state.sleepers.filter { $0.value.deadline <= now }
      for id in due.keys { state.sleepers[id] = nil }
      return due.values.map(\.continuation)
    }
    for continuation in due { continuation.resume() }
  }
}

/// How long a test waits on another task before failing. A bound for hangs, not a performance check: on a
/// 4-core Linux runner every test target shares one process, and the tests' signing (ML-DSA in BoringSSL,
/// unoptimized in debug builds) can hold every thread for over 10 s. Well under the 1-minute test limit.
public let testWaitLimit: Duration = .seconds(30)

/// Polls `condition` until it holds, for state another task reaches asynchronously. Fails after `timeout`.
public func eventually(
  timeout: Duration = testWaitLimit, _ condition: () async throws -> Bool
) async throws {
  let deadline = ContinuousClock.now.advanced(by: timeout)
  while try await !condition() {
    guard ContinuousClock.now < deadline else { throw ConditionNotReached() }
    try await Task.sleep(for: .milliseconds(1))
  }
}

public struct ConditionNotReached: Error {}

/// The task's value, waited for no longer than `timeout`. Past it the task is canceled and
/// ``TaskDidNotFinish`` thrown, whether or not the task ever ends, so a hang fails the test instead of
/// stalling the run.
public func value<T: Sendable>(
  of task: Task<T, any Error>, within timeout: Duration = testWaitLimit
) async throws -> T {
  let first = FirstResumption<T>()
  return try await withCheckedThrowingContinuation { continuation in
    first.hold(continuation)
    let timer = Task {
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, first.resume(with: .failure(TaskDidNotFinish())) else { return }
      task.cancel()
    }
    Task {
      first.resume(with: await task.result)
      timer.cancel()
    }
  }
}

public struct TaskDidNotFinish: Error {}

/// Resumes a continuation once, with whichever result arrives first.
private final class FirstResumption<T: Sendable>: Sendable {
  private let continuation = Mutex<CheckedContinuation<T, any Error>?>(nil)

  func hold(_ continuation: CheckedContinuation<T, any Error>) {
    self.continuation.withLock { $0 = continuation }
  }

  @discardableResult
  func resume(with result: Result<T, any Error>) -> Bool {
    guard let continuation = continuation.withLock({ $0.take() }) else { return false }
    continuation.resume(with: result)
    return true
  }
}
