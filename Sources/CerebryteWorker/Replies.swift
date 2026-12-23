import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// Why the worker ends a run before the run ends it.
enum StopRequest: Equatable, Sendable {
  /// The coordinator fenced the attempt: no result.
  case fenced(StopReason)
  /// Reported `canceled`, with `reason`: nil for the submitter's own verified cancel.
  case canceled(reason: String?)
  /// This node is suspended, revoked or expired in the roster it holds.
  case nodeNotActive
}

extension WorkerEngine {
  /// Acts on the coordinator's answer for each attempt the heartbeat listed. Answers for attempts it did not list
  /// are ignored.
  func settle(_ answers: [AttemptAnswer], listed: Set<AttemptReference>) async throws {
    for answer in answers {
      let reference = answer.reference
      guard listed.contains(reference) else {
        environment.logger.info(
          "unexpected_attempt_reply",
          metadata: ["job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)"])
        continue
      }
      guard let attempt = try environment.database.withConnection({ try $0.attempt(reference) }) else {
        continue
      }
      switch (answer.status, attempt.phase) {
      case (.started, .startRequested):
        if try transition(
          reference, from: .startRequested, to: .toldStarted, (.toldStarted, "heartbeat_started"))
        {
          begin(reference)
        }
      case (.started, .toldStarted):
        if awaitingConfirmation.remove(reference) != nil {
          countRecovery(.confirmedStart)
          begin(reference)
        }
      case (.withdrawn, .startRequested):
        _ = try transition(reference, from: .startRequested, to: .dropped, (.dropped, "withdrawn"))
      case (.stop(let reason, _), .startRequested):
        // Never told started, so it never ran: refused, whatever the stop or its cancel says.
        try refuseUnstarted(reference, reason: reason.rawValue)
      case (.stop(let reason, let cancel), .toldStarted), (.stop(let reason, let cancel), .executing):
        try await stopRun(attempt, for: reason, cancel: cancel)
      default:
        break
      }
    }
  }

  private func stopRun(_ attempt: WorkerAttempt, for reason: StopReason, cancel: Data?) async throws {
    let reference = attempt.reference
    switch reason {
    case .superseded, .notAssignedToNode, .unknownAttempt:
      try stop(reference, .fenced(reason))
    case .jobExpired:
      // The coordinator's word is not enough: the spec's own expiry must be past, beyond clock tolerance.
      guard currentTime > SignedObjectHeader.lastFreshSecond(expiringAt: attempt.specExpiresAt) else {
        environment.logger.info(
          "stop_not_obeyed",
          metadata: [
            "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "job_expired",
          ])
        return
      }
      try stop(reference, .canceled(reason: "job_expired"))
    case .canceled:
      guard let cancel else { return }
      if try await obey(cancel, for: attempt) { try stop(reference, .canceled(reason: nil)) }
    }
  }

  /// Whether a relayed cancel is obeyed: verified against the roster held, then recorded against replay with its
  /// content hash on this attempt alone, in one transaction. One that fails is not obeyed and the run goes on.
  ///
  /// Checked and spent at guarded time whatever the clock's state, which is safe against replay since guarded time
  /// never goes back (docs/spec/time.md, "In the coordinator and the worker"). While a forward step settles, a cancel
  /// issued on the new time is not yet valid by the old timeline: it is held, neither spent nor refused, and checked
  /// again when the coordinator relays it with a later reply.
  ///
  /// Two exchanges may check the same cancel at once; the one that finds it already kept for this attempt takes it
  /// as obeyed rather than raising it as a replay.
  func obey(_ cancel: Data, for attempt: WorkerAttempt) async throws -> Bool {
    guard let verifier = currentVerifier else { return false }
    let target = CancelTarget(
      jobID: attempt.reference.jobID, submitter: attempt.submitter, jobClass: attempt.jobClass,
      obeyedCancel: attempt.cancelHash)
    let accepted: AcceptedCancel
    switch await Self.check(cancel, for: target, with: verifier) {
    case .success(let checked):
      accepted = checked
    case .failure(.object(.notYetValid)) where environment.clockGuard.status.state == .unconfirmed:
      environment.logger.info(
        "stop_not_obeyed",
        metadata: [
          "job_id": "\(attempt.reference.jobID)", "attempt": "\(attempt.reference.attempt)",
          "reason": "\(ClockState.unconfirmed.refusalReason ?? "")",
        ])
      return false
    case .failure(let refusal):
      return try notObeyed(cancel, for: attempt.reference, refusal)
    }
    guard let current = currentVerifier else { return false }
    let now = currentTime
    do {
      try environment.database.withConnection { connection in
        try connection.transaction {
          try current.commit(accepted) { key, retainUntil, at in
            try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
          }
          try connection.keepCancel(accepted.contentHash, for: attempt.reference)
          try connection.appendEvent(
            at: now, .cancelObeyed, reference: attempt.reference, reason: "canceled")
          if accepted.acceptedUnderDevelopmentKey {
            try connection.appendEvent(
              at: now, .developmentKeyAccepted, reference: attempt.reference,
              reason: ObjectType.jobCancel.name)
          }
        }
      }
    } catch let refusal as CancelRefusal {
      return try notObeyed(cancel, for: attempt.reference, refusal)
    }
    if accepted.acceptedUnderDevelopmentKey {
      environment.logger.warning(
        "development_key_accepted",
        metadata: ["object_type": "\(ObjectType.jobCancel.name)", "job_id": "\(attempt.reference.jobID)"])
    }
    return true
  }

  private nonisolated static func check(
    _ cancel: Data, for target: CancelTarget, with verifier: WorkerVerifier
  ) async -> Result<AcceptedCancel, CancelRefusal> {
    do {
      return .success(try verifier.checkCancel(cancel, for: target))
    } catch {
      return .failure(error)
    }
  }

  /// Settles a cancel that failed its check or its commit: true if it is the cancel this attempt already keeps;
  /// otherwise raised, unless the reason is the worker's own, which refuses nothing since the cancel comes again
  /// with the next reply.
  private func notObeyed(_ cancel: Data, for reference: AttemptReference, _ refusal: CancelRefusal) throws
    -> Bool
  {
    let kept = try environment.database.withConnection { try $0.attempt(reference) }?.cancelHash
    if let kept, kept == (try? SignedObject(parsing: cancel))?.contentHash { return true }
    if refusal.recovery == nil {
      countVerificationFailure(of: .jobCancel, reason: refusal.reason)
      cancelRefused(cancel, for: reference, reason: refusal.reason)
    }
    return false
  }

  /// Counts and logs every cancel not obeyed; records and raises one at most once per attempt per interval, so a
  /// coordinator relaying cancels that fail cannot flood the alerts.
  private func cancelRefused(_ cancel: Data, for reference: AttemptReference, reason: String) {
    let now = currentTime
    var refusals = cancelRefusals[reference] ?? CancelRefusals()
    refusals.count += 1
    environment.logger.warning(
      "cancel_refused",
      metadata: [
        "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "\(reason)",
        "refusals": "\(refusals.count)",
      ])
    defer { cancelRefusals[reference] = refusals }
    let raisedAt = uptime.seconds
    if let raised = refusals.raisedAt,
      raisedAt - raised < environment.alertThresholds.cancelRefusedAlertIntervalSeconds
    {
      return
    }
    refusals.raisedAt = raisedAt
    do {
      try environment.database.withConnection {
        try $0.appendEvent(at: now, .cancelRefused, reference: reference, reason: reason)
      }
    } catch {
      environment.logger.error("worker_event_not_recorded", metadata: ["error": "\(error)"])
    }
    environment.alerts(.cancelRefused(jobID: reference.jobID, attempt: reference.attempt, reason: reason))
  }

  /// Ends a told-started attempt: its run is stopped, or, not running in this process, it ends at once.
  func stop(_ reference: AttemptReference, _ request: StopRequest) throws {
    if let execution = executions[reference] {
      stopRequests[reference] = request
      execution.cancel()
      return
    }
    guard let phase = try environment.database.withConnection({ try $0.attempt(reference) })?.phase,
      phase == .toldStarted || phase == .executing
    else { return }
    try end(reference, from: phase, request)
  }

  /// Records how a stopped attempt ended: fenced with no result, or with its result queued.
  func end(_ reference: AttemptReference, from phase: AttemptPhase, _ request: StopRequest) throws {
    switch request {
    case .fenced(let reason):
      guard try transition(reference, from: phase, to: .fenced, (.fenced, reason.rawValue)) else { return }
      cancelRefusals[reference] = nil
      awaitingConfirmation.remove(reference)
      environment.logger.warning(
        "attempt_fenced",
        metadata: [
          "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "\(reason.rawValue)",
        ])
      try raiseRepeatedFencing()
    case .canceled(let reason):
      try finish(reference, from: phase, .canceled, exitCode: nil, reason: reason)
    case .nodeNotActive:
      try finish(reference, from: phase, .infrastructureFailure, exitCode: nil, reason: "node_not_active")
    }
  }

  /// Raises `attempts_fenced_repeatedly` once enough attempts on this node were fenced within the window, at most
  /// once per window, timed on the worker's own clock. Counted from the event log, by its timestamps, so a restart
  /// does not reset the count.
  private func raiseRepeatedFencing() throws {
    let window = environment.alertThresholds.fencedAttemptsWindowSeconds
    if let raised = fencingRaisedAt, uptime.seconds - raised < window { return }
    let now = currentTime
    let fenced = try environment.database.withConnection { try $0.eventCount(.fenced, after: now - window) }
    guard fenced >= environment.alertThresholds.fencedAttemptsCount else { return }
    fencingRaisedAt = uptime.seconds
    environment.alerts(.attemptsFencedRepeatedly(count: Int(fenced), windowSeconds: window))
  }

  /// Answers `refused` for an attempt never run: asked to start; while the clock refuses new work, admitted; or told
  /// started once its spec has expired. False when it was no longer in `phase`.
  @discardableResult
  func refuseUnstarted(
    _ reference: AttemptReference, from phase: AttemptPhase = .startRequested, reason: String
  ) throws -> Bool {
    let now = currentTime
    let refused = try environment.database.withConnection { connection in
      try connection.transaction { () throws -> Bool in
        guard try connection.move(reference, from: phase, to: .refusing, at: now) else { return false }
        try queueRefusal(of: reference, reason: reason, in: connection, at: now)
        return true
      }
    }
    if refused { scheduleDelivery() }
    return refused
  }

  /// Applies the roster held to the attempts not yet ended: a node out of service stops all its work, and a
  /// submitter not active has its attempts stopped and those never started refused or dropped.
  func enforceStanding() throws {
    guard heldRoster != nil else { return }
    let now = currentTime
    let nodeActive = !standing.isOutOfService
    for attempt in try environment.database.withConnection({ try $0.liveAttempts() }) {
      let reference = attempt.reference
      if !nodeActive {
        switch attempt.phase {
        case .admitted, .startRequested:
          _ = try transition(reference, from: attempt.phase, to: .dropped, (.dropped, "node_not_active"))
        default:
          try stop(reference, .nodeNotActive)
        }
      } else if !isActive(attempt.submitter, at: now) {
        switch attempt.phase {
        case .admitted:
          _ = try transition(reference, from: .admitted, to: .dropped, (.dropped, "submitter_not_active"))
        case .startRequested:
          try refuseUnstarted(reference, reason: "submitter_not_active")
        default:
          try stop(reference, .canceled(reason: "submitter_not_active"))
        }
      }
    }
  }
}

/// The cancels not obeyed for one attempt: how many, and when one was last raised, in uptime.
struct CancelRefusals: Equatable, Sendable {
  var count = 0
  var raisedAt: Int64?
}
