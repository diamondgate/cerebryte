import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// What became of an offer.
enum AdmissionOutcome: Equatable, Sendable {
  case admitted
  /// Refused for `reason`; the refusal waits in the outbox when the offer names an attempt.
  case refused(String)
  /// The same attempt was offered before: nothing more is done.
  case duplicate
  /// The offer expired while the worker waited for a roster or its store; nothing is sent.
  case lapsed
}

/// The worker's checks of an offer, before anything is recorded.
enum OfferCheck: Sendable {
  case admitted(AdmittedJob)
  case refused(reason: String, detail: String?)
  /// Not the offer's fault: wait, fetch or check again instead of refusing.
  case recover(Recovery)
}

/// What recording an admitted offer came to.
enum RecordOutcome: Equatable, Sendable {
  case recorded
  case duplicate
  case refused(String)
  /// The verifier refused the job as it recorded it: refused for `reason`, a verification failure.
  case unverified(String)
  /// Checked under a roster since replaced, or the job's history moved: check the offer again.
  case checkAgain
  case retryStore
}

/// What a start came to.
enum StartOutcome: Equatable, Sendable {
  case toldStarted
  /// The coordinator refused it: the attempt never ran and nothing is reported.
  case dropped(String)
  /// Refused for `reason` before it was asked to start; the refusal waits in the outbox.
  case refused(String)
  /// A heartbeat reply settled the attempt meanwhile.
  case settled
}

/// Why the worker refuses an offer for reasons of its own state (docs/spec/worker.md, checks 7 and 8).
enum LocalRefusal: String {
  case insufficientCapacity = "insufficient_capacity"
  case rosterStaleForWork = "roster_stale_for_work"
}

/// Rolls back the transaction recording an offer.
struct RecordRollback: Error {
  let outcome: RecordOutcome
}

extension WorkerEngine {
  /// Verifies an offer, records it as admitted with its spec's replay record, or queues its refusal. A check that
  /// fails for the worker's own reasons refuses nothing: the worker fetches the roster, retries its store or checks
  /// again, while the offer lasts. Counted in `worker_offers_total` once admitted or refused.
  func admit(_ offer: Offer) async throws -> AdmissionOutcome {
    let outcome = try await admitting(offer)
    countOffer(outcome)
    return outcome
  }

  private func admitting(_ offer: Offer) async throws -> AdmissionOutcome {
    var backoff = Backoff()
    while true {
      try Task.checkCancellation()
      if try isRecorded(offer.reference) { return duplicate(offer) }
      // Refused for the clock without a check: the coordinator offers the job elsewhere and keeps the node in the
      // running for it (docs/spec/time.md, "In the coordinator and the worker").
      if let state = clockRefusal {
        return try refuse(offer, reason: ResultBody.clockRefusedReason, detail: state)
      }
      let outcome: RecordOutcome
      switch try await check(offer) {
      case .refused(let reason, let detail):
        let outcome = try refuse(offer, reason: reason, detail: detail)
        if outcome != .duplicate { countVerificationFailure(of: .jobSpec, reason: reason) }
        return outcome
      case .recover(.checkAgain):
        continue
      case .recover(.fetchRoster):
        let before = heldRoster?.head.contentHash
        try await heartbeat()
        guard heldRoster?.head.contentHash == before else { continue }
        outcome = .retryStore
      case .recover(.retryStore):
        outcome = .retryStore
      case .admitted(let job):
        outcome = try record(offer, job)
      }
      switch outcome {
      case .recorded: return .admitted
      case .duplicate: return duplicate(offer)
      case .refused(let reason): return .refused(reason)
      case .unverified(let reason):
        countVerificationFailure(of: .jobSpec, reason: reason)
        return .refused(reason)
      case .checkAgain: continue
      case .retryStore:
        guard currentTime <= offer.offerExpiresAt else { return .lapsed }
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
      }
    }
  }

  /// Every check of the offer through the verifier for the roster held now, off the actor, recording nothing.
  func check(_ offer: Offer) async throws -> OfferCheck {
    guard let verifier = currentVerifier else { return .recover(.fetchRoster) }
    let history = try environment.database.withConnection { try $0.history(of: offer.jobID) }
    return await Self.verify(offer, with: verifier, history: history, prekeys: prekeys.mapValues(\.key))
  }

  private nonisolated static func verify(
    _ offer: Offer, with verifier: WorkerVerifier, history: JobHistory, prekeys: [UUID: PrekeyPrivateKey]
  ) async -> OfferCheck {
    do {
      return .admitted(
        try verifier.admit(
          jobID: offer.jobID, attempt: offer.attempt, spec: offer.jobSpec, history: history,
          privateKey: { prekeys[$0] }))
    } catch {
      if let recovery = error.recovery { return .recover(recovery) }
      return .refused(reason: error.reason, detail: error.detail)
    }
  }

  /// In one transaction: the worker's own checks, the spec's replay record through the verifier for the roster
  /// held now, and the attempt, which the job's history must still allow.
  func record(_ offer: Offer, _ job: AdmittedJob) throws -> RecordOutcome {
    guard let verifier = currentVerifier, let held = heldRoster else { return .checkAgain }
    let now = currentTime
    let outcome: RecordOutcome
    do {
      outcome = try environment.database.withConnection { connection in
        try connection.transaction { () throws -> RecordOutcome in
          if try connection.attempt(offer.reference) != nil || connection.hasResult(for: offer.reference) {
            return .duplicate
          }
          if let refusal = try localRefusal(of: job, under: held, in: connection, at: now) {
            try queueRefusal(of: offer.reference, reason: refusal.rawValue, in: connection, at: now)
            return .refused(refusal.rawValue)
          }
          do throws(WorkerRefusal) {
            try verifier.commit(job) { key, retainUntil, at in
              try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
            }
          } catch {
            switch error.recovery {
            case .retryStore: throw RecordRollback(outcome: .retryStore)
            case .checkAgain, .fetchRoster: throw RecordRollback(outcome: .checkAgain)
            case nil:
              try queueRefusal(of: offer.reference, reason: error.reason, in: connection, at: now)
              return .unverified(error.reason)
            }
          }
          guard try connection.insertAttempt(WorkerAttempt(offer, job, at: now)) else {
            throw RecordRollback(outcome: .checkAgain)
          }
          try connection.appendEvent(at: now, .admitted, reference: offer.reference, reason: "verified")
          if job.acceptedUnderDevelopmentKey {
            try connection.appendEvent(
              at: now, .developmentKeyAccepted, reference: offer.reference, reason: ObjectType.jobSpec.name)
          }
          return .recorded
        }
      }
    } catch let rollback as RecordRollback {
      return rollback.outcome
    }
    if outcome == .recorded {
      environment.logger.info(
        "offer_admitted", metadata: ["job_id": "\(offer.jobID)", "attempt": "\(offer.attempt)"])
      if job.acceptedUnderDevelopmentKey {
        environment.logger.warning(
          "development_key_accepted",
          metadata: ["object_type": "\(ObjectType.jobSpec.name)", "job_id": "\(offer.jobID)"])
      }
    }
    return outcome
  }

  /// Checks 7 and 8: the job fits what the worker has left, and the roster is current enough for it.
  private func localRefusal(
    of job: AdmittedJob, under held: HeldRoster, in connection: Connection, at now: Int64
  ) throws -> LocalRefusal? {
    let holding = try connection.heldResources()
    let wanted = job.schedule.resources
    let capacity = environment.capacity
    guard holding.memoryBytes + wanted.memoryBytes <= capacity.memoryBytes,
      holding.gpus + wanted.gpus <= capacity.gpus,
      holding.macosVMSlots + wanted.macosVMSlots <= capacity.macosVMSlots
    else { return .insufficientCapacity }
    let work: WorkKind = job.payload.tiers.isEmpty ? .other : .secretBearing
    guard held.staleness.permits(work, at: now) else { return .rosterStaleForWork }
    return nil
  }

  /// Queues a refusal of an offer that failed a check, in its own transaction.
  private func refuse(_ offer: Offer, reason: String, detail: String?) throws -> AdmissionOutcome {
    let now = currentTime
    let queued = try environment.database.withConnection { connection in
      try connection.transaction { () throws -> Bool in
        if try connection.attempt(offer.reference) != nil || connection.hasResult(for: offer.reference) {
          return false
        }
        try queueRefusal(of: offer.reference, reason: reason, in: connection, at: now)
        return true
      }
    }
    guard queued else { return duplicate(offer) }
    scheduleDelivery()
    // An honest submitter never causes it: the box was corrupted or tampered with.
    if reason == SealedBoxRejection.unsealFailed.rawValue {
      environment.alerts(.payloadUnsealFailed(jobID: offer.jobID, attempt: offer.attempt))
    }
    environment.logger.info(
      "offer_refused",
      metadata: [
        "job_id": "\(offer.jobID)", "attempt": "\(offer.attempt)", "reason": "\(reason)",
        "detail": "\(detail ?? "none")",
      ])
    return .refused(reason)
  }

  /// Records the refusal and, for an offer that names an attempt, queues the signed `refused` result under the job
  /// id as offered. An attempt below 1 names none, so nothing could be reported for it.
  func queueRefusal(
    of reference: AttemptReference, reason: String, in connection: Connection, at now: Int64
  ) throws {
    try connection.appendEvent(at: now, .refused, reference: reference, reason: reason)
    guard reference.attempt >= 1 else { return }
    let result = try requestSigner.sign(
      .attemptResult,
      body: ResultBody(jobID: reference.jobID, attempt: reference.attempt, outcome: .refused, reason: reason),
      under: heldRoster)
    _ = try connection.enqueue(
      OutboxEntry(
        reference: reference, outcome: .refused, exitCode: nil, reason: reason, object: result.encoded,
        queuedAt: now))
  }

  private func isRecorded(_ reference: AttemptReference) throws -> Bool {
    try environment.database.withConnection { connection in
      try connection.attempt(reference) != nil || connection.hasResult(for: reference)
    }
  }

  private func duplicate(_ offer: Offer) -> AdmissionOutcome {
    environment.logger.info(
      "duplicate_offer", metadata: ["job_id": "\(offer.jobID)", "attempt": "\(offer.attempt)"])
    return .duplicate
  }

  // MARK: Start

  /// Asks the coordinator to start an admitted attempt; only once told `started` may it run. Sent again unchanged
  /// after a failure while valid, then signed afresh. A heartbeat reply may settle the attempt meanwhile.
  func start(_ reference: AttemptReference) async throws -> StartOutcome {
    if let state = clockRefusal { return try refuseForTheClock(reference, state: state) }
    guard try transition(reference, from: .admitted, to: .startRequested, nil) else { return .settled }
    var backoff = Backoff()
    var request = try requestSigner.sign(.attemptStart, body: reference, under: heldRoster)
    while true {
      try Task.checkCancellation()
      let answer = await environment.transport.send(.start(request.encoded, reference))
      guard try environment.database.withConnection({ try $0.attempt(reference) })?.phase == .startRequested
      else { return .settled }
      switch answer {
      case .accepted:
        guard
          try transition(reference, from: .startRequested, to: .toldStarted, (.toldStarted, "start_accepted"))
        else { return .settled }
        begin(reference)
        return .toldStarted
      case .refused(let problem) where problem.isRetryable:
        if problem.isRosterChanged { countResend(of: .attemptStart) }
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: honoredRetryAfter(problem), random: environment.random))
      case .refused(let problem):
        return try drop(reference, from: .startRequested, reason: problem.reason)
      case .unreachable, .notSent, .heldBack, .heartbeat, .offer, .noOffer, .prekeyHeld:
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
      }
      if request.expiresAt <= currentTime {
        request = try requestSigner.sign(.attemptStart, body: reference, under: heldRoster)
      }
    }
  }

  /// Refuses an attempt admitted before the clock refused new work, as an offer would be refused then.
  private func refuseForTheClock(_ reference: AttemptReference, state: String) throws -> StartOutcome {
    let reason = ResultBody.clockRefusedReason
    guard try refuseUnstarted(reference, from: .admitted, reason: reason) else { return .settled }
    environment.logger.info(
      "offer_refused",
      metadata: [
        "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "\(reason)",
        "detail": "\(state)",
      ])
    return .refused(reason)
  }

  /// Drops an attempt that never ran, for `reason`: one the coordinator refused to start.
  private func drop(_ reference: AttemptReference, from phase: AttemptPhase, reason: String) throws
    -> StartOutcome
  {
    guard try transition(reference, from: phase, to: .dropped, (.dropped, reason)) else { return .settled }
    environment.logger.info(
      "attempt_dropped",
      metadata: ["job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "\(reason)"])
    return .dropped(reason)
  }

  /// Moves an attempt and records why, in one transaction; false when it was no longer in `from`.
  func transition(
    _ reference: AttemptReference, from: AttemptPhase, to: AttemptPhase, _ event: (WorkerEventKind, String)?
  ) throws -> Bool {
    let now = currentTime
    return try environment.database.withConnection { connection in
      try connection.transaction { () throws -> Bool in
        guard try connection.move(reference, from: from, to: to, at: now) else { return false }
        if let (kind, reason) = event {
          try connection.appendEvent(at: now, kind, reference: reference, reason: reason)
        }
        return true
      }
    }
  }
}

extension WorkerAttempt {
  /// An admitted offer, as first recorded.
  init(_ offer: Offer, _ job: AdmittedJob, at now: Int64) {
    self.init(
      reference: offer.reference, spec: offer.jobSpec, submitter: job.submitter,
      jobClass: job.schedule.jobClass,
      retrySafety: job.schedule.retrySafety, maxRuntimeSeconds: job.schedule.maxRuntimeSeconds,
      specExpiresAt: job.expiresAt, resources: job.schedule.resources, phase: .admitted, admittedAt: now,
      offerExpiresAt: offer.offerExpiresAt)
  }
}

extension Offer {
  var reference: AttemptReference { AttemptReference(jobID: jobID, attempt: attempt) }
}
