import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// Why the worker ends a run before the run ends it.
enum StopRequest: Equatable, Sendable {
  /// The coordinator fenced the attempt: no result.
  case fenced(StopReason)
  /// Reported `cancelled`, with `reason`: nil for the submitter's own verified cancel.
  case cancelled(reason: String?)
  /// This node is suspended, revoked or expired in the roster it holds.
  case nodeNotActive
}

extension WorkerEngine {
  /// Acts on the coordinator's answer for each attempt the heartbeat listed (docs/spec/worker.md, "Heartbeat
  /// replies"). Answers for attempts it did not list are ignored.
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
        if awaitingConfirmation.remove(reference) != nil { begin(reference) }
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
      guard currentTime > attempt.specExpiresAt + SignedObjectVerifier.clockTolerance else {
        environment.logger.info(
          "stop_not_obeyed",
          metadata: [
            "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "job_expired",
          ])
        return
      }
      try stop(reference, .cancelled(reason: "job_expired"))
    case .cancelled:
      guard let cancel else { return }
      if try await obey(cancel, for: attempt) { try stop(reference, .cancelled(reason: nil)) }
    }
  }

  /// Whether a relayed cancel is obeyed: verified against the roster held, then recorded against replay with its
  /// content hash on this attempt alone, in one transaction. One that fails is not obeyed and the run goes on.
  private func obey(_ cancel: Data, for attempt: WorkerAttempt) async throws -> Bool {
    guard let verifier = currentVerifier else { return false }
    let target = CancelTarget(
      jobID: attempt.reference.jobID, submitter: attempt.submitter, jobClass: attempt.jobClass,
      obeyedCancel: attempt.cancelHash)
    let accepted: AcceptedCancel
    switch await Self.check(cancel, for: target, with: verifier) {
    case .success(let checked):
      accepted = checked
    case .failure(let refusal):
      // A reason of the worker's own refuses nothing: the cancel comes again with the next reply.
      if refusal.recovery == nil { cancelRefused(cancel, for: attempt.reference, reason: refusal.reason) }
      return false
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
            at: now, .cancelObeyed, reference: attempt.reference, reason: "cancelled")
          if accepted.acceptedUnderDevelopmentKey {
            try connection.appendEvent(
              at: now, .developmentKeyAccepted, reference: attempt.reference,
              reason: ObjectType.jobCancel.name)
          }
        }
      }
    } catch let refusal as CancelRefusal {
      if refusal.recovery == nil { cancelRefused(cancel, for: attempt.reference, reason: refusal.reason) }
      return false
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

  /// Records and raises a cancel not obeyed, once per cancel and attempt: it is relayed with every reply.
  private func cancelRefused(_ cancel: Data, for reference: AttemptReference, reason: String) {
    let hash = (try? SignedObject(parsing: cancel).contentHash) ?? cancel
    guard refusedCancels.insert(CancelKey(reference: reference, contentHash: hash)).inserted else { return }
    let now = currentTime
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
      environment.logger.warning(
        "attempt_fenced",
        metadata: [
          "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "\(reason.rawValue)",
        ])
      try raiseRepeatedFencing()
    case .cancelled(let reason):
      try finish(reference, from: phase, .cancelled, exitCode: nil, reason: reason)
    case .nodeNotActive:
      try finish(reference, from: phase, .infrastructureFailure, exitCode: nil, reason: "node_not_active")
    }
  }

  /// Raises `attempts_fenced_repeatedly` once enough attempts on this node were fenced within the window, at most
  /// once per window. Counted from the event log, so a restart does not reset the count.
  private func raiseRepeatedFencing() throws {
    let now = currentTime
    if let raised = fencingRaisedAt, now - raised < Self.fencedAttemptsWindow { return }
    let fenced = try environment.database.withConnection {
      try $0.eventCount(.fenced, after: now - Self.fencedAttemptsWindow)
    }
    guard fenced >= Self.fencedAttemptsAlertCount else { return }
    fencingRaisedAt = now
    environment.alerts(.attemptsFencedRepeatedly(count: fenced, windowSeconds: Self.fencedAttemptsWindow))
  }

  /// Answers `refused` for an attempt asked to start and never told started.
  func refuseUnstarted(_ reference: AttemptReference, reason: String) throws {
    let now = currentTime
    let refused = try environment.database.withConnection { connection in
      try connection.transaction { () throws -> Bool in
        guard try connection.move(reference, from: .startRequested, to: .refusing, at: now) else {
          return false
        }
        try queueRefusal(of: reference, reason: reason, in: connection, at: now)
        return true
      }
    }
    if refused { scheduleDelivery() }
  }

  /// Applies the roster held to the attempts not yet ended (Q11): a node not active stops all its work, and a
  /// submitter not active has its attempts stopped and those never started refused or dropped.
  func enforceStanding() throws {
    guard heldRoster != nil else { return }
    let now = currentTime
    let nodeActive = standing != .notActive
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
          try stop(reference, .cancelled(reason: "submitter_not_active"))
        }
      }
    }
  }
}

/// A cancel relayed for one attempt.
struct CancelKey: Hashable, Sendable {
  let reference: AttemptReference
  let contentHash: Data
}
