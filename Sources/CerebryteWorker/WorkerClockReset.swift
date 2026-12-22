import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

// A signed `clock-reset` replaces a mark a clock that ran ahead left in the future (docs/spec/time.md, "Reset"). The
// coordinator only relays it: the worker verifies it against the roster it holds and applies it only through its
// guard's checks.

/// Where a reset reached the worker from.
enum ClockResetSource: String, Sendable {
  /// A heartbeat's answer, or a heartbeat refused `stale_heartbeat`.
  case heartbeat
  /// `cerebryte-worker clock-reset`, through the state directory.
  case handoff
}

extension HeartbeatClock {
  /// The guard's state and mark, and the latest reset it applied, as a heartbeat reports them, with the time it is
  /// signed at and the last exchange.
  init(_ status: ClockStatus, appliedReset: Data?, sentAt: Int64, lastExchange: HeartbeatExchange?) {
    let state: HeartbeatClockState =
      switch status.state {
      case .ok: .ok
      case .holding: .holding
      case .behind: .behind
      case .unconfirmed: .unconfirmed
      case .quarantined: .quarantined
      }
    self.init(
      state: state, highWater: status.highWater, appliedReset: appliedReset, sentAtMilliseconds: sentAt,
      lastExchange: lastExchange)
  }
}

extension WorkerEngine {
  /// How many refused resets are remembered, so each is logged and counted once however often it is relayed.
  static let refusedResetsRemembered = 64

  /// Applies `encoded`, a `clock-reset`, when it verifies against the roster held and the guard takes it; logs and
  /// counts it as `clock_reset_refused` otherwise, once per object. Returns whether it was applied.
  @discardableResult
  func applyClockReset(_ encoded: Data, from source: ClockResetSource) -> Bool {
    guard let refusal = attemptClockReset(encoded) else { return true }
    refuseClockReset(encoded, reason: refusal, from: source)
    return false
  }

  /// Applies `encoded` when it verifies and the guard takes it, then raises it and carries out its quarantine; nil
  /// then, or the reason it was refused.
  private func attemptClockReset(_ encoded: Data) -> String? {
    let verified: VerifiedClockReset
    do {
      verified = try verifiedClockReset(encoded)
    } catch {
      return error.reason
    }
    let reset = ClockReset(verified)
    // The worker's own limit, never the coordinator's word; the guard holds it to the backwards limit.
    let limit = Duration.milliseconds(environment.limits.clockOffsetRefuseMilliseconds)
    let events: [ClockEvent]
    do {
      events = try environment.clockGuard.applyReset(
        reset, nodeID: environment.identity.nodeID, agreementLimit: limit)
    } catch {
      return error.rawValue
    }
    recordClockEvents(events)
    metrics.increment(MetricCatalogue.clockResetAppliedTotal)
    if verified.acceptedUnderDevelopmentKey {
      environment.logger.warning(
        "development_key_accepted", metadata: ["object_type": "\(ObjectType.clockReset.name)"])
    }
    environment.alerts(
      .clockResetApplied(
        replacedHighWater: reset.replacesHighWater, highWater: environment.clockGuard.status.highWater,
        resetHash: reset.object.contentHash.lowercaseHex))
    carryOutClockQuarantine()
    return nil
  }

  /// Carries out the quarantine a reset began, if one is pending (docs/spec/time.md, "Quarantine"): deletes every
  /// prekey no attempt not yet ended was sealed to, drops a checkpoint dated ahead of the new time, then ends the
  /// quarantine and makes and publishes a new prekey. A step that fails is logged and the whole is carried out
  /// again at the next check; each step done changes nothing the second time.
  func carryOutClockQuarantine() {
    guard environment.clockGuard.status.state == .quarantined else { return }
    do {
      try deletePrekeysForQuarantine()
      // Ahead by more than the clock tolerance: one the node would now refuse as not yet valid.
      if let issuedAt = try dropCheckpoint(issuedAfter: currentTime + SignedObjectVerifier.clockTolerance) {
        environment.logger.info(
          "dated_ahead_dropped",
          metadata: ["object_type": "\(ObjectType.rosterCheckpoint.name)", "issued_at": "\(issuedAt)"])
      }
      recordClockEvents(try environment.clockGuard.completeQuarantine())
      try maintainPrekeys()
    } catch {
      environment.logger.error("clock_quarantine_failed", metadata: ["error": "\(error)"])
    }
  }

  /// Refusals of a reset handed over that pass by themselves: no roster held yet, or none as new as the reset's, a
  /// store that failed, a quarantine still to complete, a clock the operator has still to correct, or is
  /// correcting, so that it agrees with the reset. The reset is kept for them until it expires.
  static let passingHandoffRefusals: Set<String> = [
    "roster_unavailable", "roster_stale", "store_unavailable", ClockResetRefusal.quarantinePending.rawValue,
    ClockResetRefusal.clockDisagrees.rawValue,
  ]

  /// Takes up the reset handed over in the state directory, if one waits, and applies it. It is removed once applied
  /// or refused for good, and kept, its refusal logged once, through a refusal that passes by itself until it has
  /// expired by the worker's raw clock: the file is the operator's only copy, and carries no authority. One the
  /// worker cannot read is left, and logged once until it is taken up.
  func takeHandedOverReset() {
    let handoff = environment.clockResetHandoff
    let handedOver: HandedOver?
    do {
      handedOver = try handoff.read()
    } catch .tooLarge {
      refuseClockReset(Data(), reason: "too_large", from: .handoff)
      return
    } catch {
      logUnreadableHandoff(error)
      return
    }
    handoffUnreadable = false
    guard let handedOver else { return }
    let waiting = handedOver.object
    guard var refusal = attemptClockReset(waiting) else {
      removeHandoff(handedOver)
      return
    }
    if Self.passingHandoffRefusals.contains(refusal) {
      guard isExpired(waiting) else {
        let kept = KeptHandoff(object: waiting, reason: refusal)
        if keptHandoff != kept { refuseClockReset(waiting, reason: refusal, from: .handoff) }
        keptHandoff = kept
        return
      }
      refusal = ClockResetRefusal.expired.rawValue
    }
    removeHandoff(handedOver)
    refuseClockReset(waiting, reason: refusal, from: .handoff)
  }

  private func removeHandoff(_ handedOver: HandedOver) {
    keptHandoff = nil
    do {
      try environment.clockResetHandoff.remove(handedOver)
    } catch {
      logUnreadableHandoff(error)
    }
  }

  /// Whether `encoded` has expired by the worker's raw clock, as the guard judges a reset's expiry.
  private func isExpired(_ encoded: Data) -> Bool {
    guard let object = try? SignedObject(parsing: encoded) else { return true }
    return wholeSeconds(environment.clockGuard.rawClock.now()) > object.header.expiresAt
  }

  /// Logs once, until a reset is taken up, that the file waiting cannot be read or removed: what is wrong with it
  /// and where it is. One other users could write was perhaps not the operator's: remove it and hand the reset over
  /// again.
  private func logUnreadableHandoff(_ error: ClockResetHandoffError) {
    if !handoffUnreadable {
      environment.logger.error(
        "clock_reset_handoff_unreadable",
        metadata: [
          "reason": "\(error.reason)", "path": "\(environment.clockResetHandoff.path)",
          "fix":
            "it must be a regular file this user owns with mode 0600: remove it and hand the reset over again",
        ])
    }
    handoffUnreadable = true
  }

  /// `encoded` verified against the roster held; refused with `roster_unavailable` before one is.
  private func verifiedClockReset(_ encoded: Data) throws(ClockResetVerificationRefusal) -> VerifiedClockReset
  {
    guard let held = heldRoster else { throw .rosterUnavailable }
    do {
      return try ClockResetVerifier(
        fleetID: environment.trust.fleetID, trust: environment.trust.rosters,
        clock: environment.clockGuard.clock
      ).verify(encoded, current: held.head, highestEpochSeen: held.highestEpochSeen)
    } catch {
      throw .rejected(error)
    }
  }

  private func refuseClockReset(_ encoded: Data, reason: String, from source: ClockResetSource) {
    // Each handed over is the operator's own attempt: logged every time.
    let key = (try? SignedObject(parsing: encoded))?.contentHash ?? encoded
    guard refusedResets.insert(key) || source == .handoff else { return }
    metrics.increment(MetricCatalogue.clockResetRefusedTotal, labels: [LabelValue(Reason(token: reason))])
    environment.logger.warning(
      "clock_reset_refused", metadata: ["reason": "\(reason)", "source": "\(source.rawValue)"])
  }
}

/// A reset handed over and kept for a refusal that passes by itself, with that refusal.
struct KeptHandoff: Equatable {
  let object: Data
  let reason: String
}

/// Why a reset did not verify on the worker.
enum ClockResetVerificationRefusal: Error {
  /// No roster is held yet to verify it against.
  case rosterUnavailable
  case rejected(ClockResetRejection)

  var reason: String {
    switch self {
    case .rosterUnavailable: "roster_unavailable"
    case .rejected(let rejection): rejection.reason
    }
  }
}
