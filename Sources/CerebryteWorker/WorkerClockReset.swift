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
  /// The guard's state and mark, and the latest reset it applied, as a heartbeat reports them.
  init(_ status: ClockStatus, appliedReset: Data?) {
    let state: HeartbeatClockState =
      switch status.state {
      case .ok: .ok
      case .holding: .holding
      case .behind: .behind
      case .unconfirmed: .unconfirmed
      case .quarantined: .quarantined
      }
    self.init(state: state, highWater: status.highWater, appliedReset: appliedReset)
  }
}

extension WorkerEngine {
  /// How many refused resets are remembered, so each is logged and counted once however often it is relayed.
  static let refusedResetsRemembered = 64

  /// Applies `encoded`, a `clock-reset`, when it verifies against the roster held and the guard takes it; logs and
  /// counts it as `clock_reset_refused` otherwise, once per object. Returns whether it was applied.
  @discardableResult
  func applyClockReset(_ encoded: Data, from source: ClockResetSource) -> Bool {
    let verified: VerifiedClockReset
    do {
      verified = try verifiedClockReset(encoded)
    } catch {
      refuseClockReset(encoded, reason: error.reason, from: source)
      return false
    }
    let reset = ClockReset(verified)
    let limit = Duration.seconds(environment.clockGuard.settings.backwardsLimitSeconds)
    let events: [ClockEvent]
    do {
      events = try environment.clockGuard.applyReset(
        reset, nodeID: environment.identity.nodeID, agreementLimit: limit)
    } catch {
      refuseClockReset(encoded, reason: error.rawValue, from: source)
      return false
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
    return true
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

  /// Takes up and applies a reset handed over, if one waits. One the worker cannot read is left, and logged once
  /// until it is taken up.
  func takeHandedOverReset() {
    let taken: Data?
    do {
      taken = try environment.clockResetHandoff.take()
    } catch .tooLarge {
      refuseClockReset(Data(), reason: "too_large", from: .handoff)
      return
    } catch {
      if !handoffUnreadable {
        environment.logger.error("clock_reset_handoff_unreadable", metadata: ["error": "\(error)"])
      }
      handoffUnreadable = true
      return
    }
    handoffUnreadable = false
    guard let taken else { return }
    applyClockReset(taken, from: .handoff)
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
