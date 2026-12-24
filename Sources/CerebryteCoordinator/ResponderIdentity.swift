import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import Logging
import Synchronization

/// Why the coordinator cannot answer sessions now: the `reason` its `session_refused` line gives.
struct SessionUnavailable: Error, Equatable {
  /// `not_enrolled`, `key_unusable`, `store_unavailable`, or how the current roster lists the pinned identity
  /// (`identity_not_active`, `identity_key_mismatch`, `identity_not_listed`, `roster_unavailable`).
  let reason: String
}

/// The identity the coordinator answers sessions as (docs/spec/enrollment.md, "The coordinator"): the node id its
/// enrollment pinned, signing with the key `loadKey` loads, once that key is the one pinned; and only while the
/// current roster lists the id as current under that key. Anyone can ask, so asking costs no turn of the queue: the
/// standing is read from the roster held, the pin, which never changes once made, is kept once found and looked for
/// at most once a second until then, and the key is loaded by one session at a time, the others asking meanwhile
/// taking its outcome. A key that cannot sign as the pin, for a definite reason (``KeyLoadFailure``), stays unusable
/// until the coordinator restarts; one that failed to load for a reason that passes is loaded again at most once a
/// second. Each failed load is counted in `coordinator_key_load_failures_total`, and logged once per cause per
/// `failureLogWindow`, since anyone can cause one, with the number not logged since and the number so far; a load
/// that succeeds after failures is logged with their number.
final class ResponderIdentity: Sendable {
  typealias KeyLoader = @Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey

  private struct Loaded: Sendable {
    let pinned: CoordinatorIdentity
    let identity: SessionIdentity
  }

  private typealias Outcome = Result<Loaded, SessionUnavailable>

  private enum Held: Sendable {
    case unread
    /// Refused for `reason` as of this second: no pin yet, or a key that failed to load for a reason that passes.
    case refused(reason: String, checkedAt: Int64)
    /// A read of the pin and the key under way: every session that asks meanwhile takes its outcome.
    case reading(Task<Outcome, Never>)
    case unusable
    case loaded(Loaded)
  }

  private enum Step {
    case settled(Outcome)
    case waiting(Task<Outcome, Never>)
  }

  /// The loads that failed so far, and which of them were logged.
  private struct Failures: Sendable {
    var count = 0
    var logged: EventWindow
  }

  private let queue: JobQueue
  private let loadKey: KeyLoader?
  private let clock: any VerifyingClock
  private let logger: Logger
  private let held = Mutex(Held.unread)
  private let failures: Mutex<Failures>

  /// - Parameters:
  ///   - loadKey: loads the key in the coordinator's state directory; nil for a coordinator that has none.
  ///   - failureLogWindow: seconds between two `coordinator_key_load_failed` lines of one cause.
  init(
    queue: JobQueue, loadKey: KeyLoader?, clock: any VerifyingClock, logger: Logger, failureLogWindow: Int64
  ) {
    self.queue = queue
    self.loadKey = loadKey
    self.clock = clock
    self.logger = logger
    failures = Mutex(Failures(logged: EventWindow(seconds: failureLogWindow)))
  }

  private var now: Int64 { wholeSeconds(clock.now()) }

  func current() async throws(SessionUnavailable) -> SessionIdentity {
    let loaded = try await load()
    let standing = CoordinatorStanding(
      of: loaded.pinned.nodeID, publicKey: loaded.pinned.publicKey, in: queue.heldRoster?.roster, at: now)
    guard standing == .current else { throw SessionUnavailable(reason: standing.rawValue) }
    return loaded.identity
  }

  private func load() async throws(SessionUnavailable) -> Loaded {
    // The second is read under the lock, as the session decides: one read before it could be older than a refusal
    // a load has just left, and would load again at once.
    let step = held.withLock { held -> Step in
      let now = self.now
      switch held {
      case .loaded(let loaded): return .settled(.success(loaded))
      case .unusable: return .settled(.failure(SessionUnavailable(reason: "key_unusable")))
      case .refused(let reason, let checkedAt) where checkedAt == now:
        return .settled(.failure(SessionUnavailable(reason: reason)))
      case .reading(let reading): return .waiting(reading)
      case .unread, .refused:
        let reading = Task { self.settle(await self.read(at: now)) }
        held = .reading(reading)
        return .waiting(reading)
      }
    }
    switch step {
    case .settled(let outcome): return try outcome.get()
    case .waiting(let reading): return try await reading.value.get()
    }
  }

  /// Leaves `read`'s outcome for the sessions that ask next, and answers it.
  private func settle(_ read: (outcome: Outcome, next: Held)) -> Outcome {
    held.withLock { $0 = read.next }
    return read.outcome
  }

  /// Reads the pin and loads the key: the outcome, and what is held for the sessions after it.
  private func read(at now: Int64) async -> (outcome: Outcome, next: Held) {
    let pinned: CoordinatorIdentity?
    do {
      pinned = try await queue.coordinatorIdentity()
    } catch {
      return (.failure(SessionUnavailable(reason: "store_unavailable")), .unread)
    }
    guard let pinned else {
      return (
        .failure(SessionUnavailable(reason: "not_enrolled")), .refused(reason: "not_enrolled", checkedAt: now)
      )
    }
    let unusable = SessionUnavailable(reason: "key_unusable")
    guard let loadKey else { return (.failure(unusable), .unusable) }
    let key: any CompositeSigningKey
    do {
      key = try loadKey(pinned)
    } catch {
      let failure = (error as? any KeyLoadError)?.keyLoadFailure ?? .definite(cause: "other")
      record(failure, of: pinned, at: now)
      return (
        .failure(unusable),
        failure.isTransient ? .refused(reason: unusable.reason, checkedAt: now) : .unusable
      )
    }
    guard key.publicKey.rawRepresentation == pinned.publicKey else {
      record(.definite(cause: "key_not_pinned"), of: pinned, at: now)
      return (.failure(unusable), .unusable)
    }
    let failed = failures.withLock { $0.count }
    if failed > 0 {
      logger.info(
        "coordinator_key_loaded", metadata: ["node_id": "\(pinned.nodeID)", "failures": "\(failed)"])
    }
    let loaded = Loaded(pinned: pinned, identity: SessionIdentity(id: pinned.nodeID, key: key))
    return (.success(loaded), .loaded(loaded))
  }

  /// Counts a failed load, and logs it unless one of its cause was logged within the window: by its kind and cause
  /// only, never a path or anything of the key.
  private func record(_ failure: KeyLoadFailure, of pinned: CoordinatorIdentity, at now: Int64) {
    let kind: KeyLoadFailureKind = failure.isTransient ? .transient : .definite
    queue.metrics.increment(MetricCatalog.coordinatorKeyLoadFailuresTotal, labels: [LabelValue(kind)])
    let (failed, suppressed) = failures.withLock { failures in
      failures.count += 1
      return (failures.count, failures.logged.admit(failure.cause, at: now))
    }
    guard let suppressed else { return }
    logger.log(
      level: failure.isTransient ? .warning : .error, "coordinator_key_load_failed",
      metadata: [
        "node_id": "\(pinned.nodeID)", "reason": "\(kind.rawValue)", "cause": "\(failure.cause)",
        "suppressed": "\(suppressed)", "failures": "\(failed)",
      ])
  }
}
