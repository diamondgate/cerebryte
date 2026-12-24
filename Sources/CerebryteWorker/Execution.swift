import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

/// How a run ended.
enum RunEnding: Equatable, Sendable {
  case exited(Int64)
  /// Stopped at the job's maximum runtime.
  case timedOut
  /// The executor failed for reasons not the job's own.
  case failed
  /// Stopped from outside the run.
  case canceled
}

extension WorkerEngine {
  /// Runs a told-started attempt in its own task. Nothing is run twice: an attempt already running is left.
  func begin(_ reference: AttemptReference) {
    guard executions[reference] == nil else { return }
    executions[reference] = Task { await self.execute(reference) }
    gaugeRunningAttempts()
  }

  /// Records the attempt as executing, then runs it under its maximum runtime and records how it ended with its
  /// signed result. A run stopped by the worker's own shutdown records nothing: after a restart it is an
  /// interrupted run.
  private func execute(_ reference: AttemptReference) async {
    defer {
      executions[reference] = nil
      stopRequests[reference] = nil
      gaugeRunningAttempts()
    }
    do {
      guard let attempt = try environment.database.withConnection({ try $0.attempt(reference) }),
        attempt.phase == .toldStarted
      else { return }
      if let request = stopRequests[reference] ?? standingStop(for: attempt) {
        try end(reference, from: .toldStarted, request)
        return
      }
      // Never begun once the spec has expired, beyond clock tolerance, whatever the coordinator said: a recovered
      // attempt is told `started` for as long as its job is `outcome_unknown`. The refusal says it never ran.
      if currentTime > SignedObjectHeader.lastFreshSecond(expiringAt: attempt.specExpiresAt) {
        let reason = ResultBody.jobExpiredReason
        if try refuseUnstarted(reference, from: .toldStarted, reason: reason) {
          environment.logger.info(
            "attempt_refused",
            metadata: [
              "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "reason": "\(reason)",
            ])
        }
        return
      }
      guard try transition(reference, from: .toldStarted, to: .executing, (.executing, "told_started")) else {
        return
      }
      let ending: RunEnding
      switch task(of: attempt.spec) {
      case .success(let task):
        ending = await Self.run(
          task, executor: environment.executor, clock: environment.clock, limit: attempt.maxRuntimeSeconds)
      case .failure(let refusal):
        // Admitted, so it opened then: the prekey or the roster changed since, or the store did.
        try finish(reference, .infrastructureFailure, exitCode: nil, reason: refusal.reason)
        return
      }
      switch ending {
      case .exited(let code):
        try finish(reference, code == 0 ? .succeeded : .failed, exitCode: code, reason: nil)
      case .timedOut:
        try finish(reference, .failed, exitCode: nil, reason: "max_runtime_exceeded")
      case .failed:
        try finish(reference, .infrastructureFailure, exitCode: nil, reason: "executor_failed")
      case .canceled:
        // Stopped by the worker, or by its own shutdown, which records nothing. An executor that reports itself
        // canceled when neither stopped it failed.
        if let request = stopRequests[reference] {
          try end(reference, from: .executing, request)
        } else if !Task.isCancelled {
          try finish(reference, .infrastructureFailure, exitCode: nil, reason: "executor_canceled")
        }
      }
    } catch {
      environment.logger.error(
        "attempt_execution_failed",
        metadata: ["job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "error": "\(error)"])
    }
  }

  /// The task a stored, verified spec carries, its payload opened again: the plaintext is never stored.
  private func task(of spec: Data) -> Result<JobTask, WorkerRefusal> {
    let body: JobSpecBody
    let object: SignedObject
    do {
      object = try SignedObject(parsing: spec)
      body = try StrictJSONBody.decode(JobSpecBody.self, from: object.body)
    } catch {
      return .failure(.invalidPayload(InvalidPayload(detail: "the stored spec no longer decodes")))
    }
    let minimumSuite = SignatureSuite(rawValue: heldRoster?.head.document.minimumSuite ?? 0)
    do throws(PayloadSealRejection) {
      let plaintext = try body.openedPayload(
        of: object.header, as: environment.identity.nodeID, minimumSuite: minimumSuite,
        privateKey: prekeyKey)
      do throws(InvalidPayload) {
        return .success(try ValidPayload(decoding: plaintext).task)
      } catch {
        return .failure(.invalidPayload(error))
      }
    } catch {
      return .failure(.sealedPayload(error))
    }
  }

  /// Runs `task` until it ends or `limit` seconds pass on the worker's monotonic clock, whichever is first.
  private nonisolated static func run(
    _ task: JobTask, executor: any TaskExecutor, clock: any Clock<Duration>, limit: Int64
  ) async -> RunEnding {
    await withTaskGroup(of: RunEnding?.self) { group in
      group.addTask {
        do {
          return .exited(try await executor.run(task))
        } catch is CancellationError {
          return .canceled
        } catch {
          return .failed
        }
      }
      group.addTask {
        do {
          try await clock.sleep(for: .seconds(limit))
          return .timedOut
        } catch {
          return nil
        }
      }
      for await ending in group {
        guard let ending else { continue }
        group.cancelAll()
        return ending
      }
      return .canceled
    }
  }

  /// What the roster held says of a run about to begin: none for a node out of service or a submitter not active.
  private func standingStop(for attempt: WorkerAttempt) -> StopRequest? {
    guard heldRoster != nil else { return nil }
    if standing.isOutOfService { return .nodeNotActive }
    if !isActive(attempt.submitter, at: currentTime) { return .canceled(reason: "submitter_not_active") }
    return nil
  }

  /// Records how the attempt ended and queues its signed result, in one transaction.
  func finish(
    _ reference: AttemptReference, from phase: AttemptPhase = .executing, _ outcome: Outcome,
    exitCode: Int64?,
    reason: String?
  ) throws {
    let now = currentTime
    let result = try requestSigner.sign(
      .attemptResult,
      body: ResultBody(
        jobID: reference.jobID, attempt: reference.attempt, outcome: outcome, exitCode: exitCode,
        reason: reason),
      under: heldRoster)
    cancelRefusals[reference] = nil
    awaitingConfirmation.remove(reference)
    try environment.database.withConnection { connection in
      try connection.transaction {
        guard try connection.move(reference, from: phase, to: .finished, at: now) else { return }
        try connection.appendEvent(
          at: now, .finished, reference: reference, reason: reason ?? outcome.rawValue)
        _ = try connection.enqueue(
          OutboxEntry(
            reference: reference, outcome: outcome, exitCode: exitCode, reason: reason,
            object: result.encoded,
            queuedAt: now))
      }
    }
    environment.logger.info(
      "attempt_finished",
      metadata: [
        "job_id": "\(reference.jobID)", "attempt": "\(reference.attempt)", "outcome": "\(outcome.rawValue)",
        "reason": "\(reason ?? "none")",
      ])
    scheduleDelivery()
  }

  // MARK: Results

  /// Delivers every result waiting in the outbox, in its own task; a request while one runs makes it look again.
  func scheduleDelivery() {
    deliveryRequested = true
    guard deliveryTask == nil else { return }
    deliveryTask = Task { await self.deliverPending() }
  }

  private func deliverPending() async {
    defer { deliveryTask = nil }
    while deliveryRequested, !Task.isCancelled {
      deliveryRequested = false
      do {
        for entry in try environment.database.withConnection({ try $0.pendingResults() }) {
          try await deliver(entry)
        }
      } catch is CancellationError {
        return
      } catch {
        environment.logger.error("result_delivery_failed", metadata: ["error": "\(error)"])
        return
      }
    }
  }

  /// Sends a result until the coordinator answers it, through any outage: the same bytes after every failure while they
  /// are valid, then a newly signed copy of the same result. A refusal for the node's own standing keeps it for the
  /// next heartbeat; one saying the coordinator has moved on ends it unconfirmed.
  private func deliver(_ entry: OutboxEntry) async throws {
    var entry = entry
    var backoff = Backoff()
    var skewBackoff = environment.limits.clockSkewBackoff
    while true {
      try Task.checkCancellation()
      if let unsettled = unsettledResults[entry.reference] { countResultRetry(unsettled) }
      if try needsSigningAgain(entry.object) { entry = try signAgain(entry) }
      switch await environment.transport.send(.result(entry.object, entry.reference)) {
      case .accepted:
        clocksAgree()
        try answered(entry, "accepted")
        return
      case .refused(let problem) where problem.isRetryable:
        if problem.isRosterChanged { countResend(of: .attemptResult) }
        unsettledResults[entry.reference] = Reason(token: problem.reason)
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: honoredRetryAfter(problem), random: environment.random))
      case .refused(let problem) where suspectClockSkew(problem):
        // Not the result's fault: kept, and signed again once the clocks may agree (cerebryte#23).
        environment.logger.warning("result_kept", metadata: logged(entry, reason: problem.reason))
        unsettledResults[entry.reference] = Reason(token: problem.reason)
        try await environment.clock.sleep(
          for: skewBackoff.next(retryAfterSeconds: nil, random: environment.random))
        entry = try signAgain(entry)
        continue
      case .refused(let problem) where problem.status == 409 && Self.movedOnReasons.contains(problem.reason):
        try answered(entry, problem.reason)
        // A refusal for an attempt fenced before it was told started expects the coordinator to have moved on.
        if entry.outcome == .refused, let reason = entry.reason, StopReason(rawValue: reason)?.fences == true
        {
          environment.logger.info("result_after_fencing", metadata: logged(entry, reason: problem.reason))
          return
        }
        environment.alerts(
          .resultDeliveryUnconfirmed(
            jobID: entry.reference.jobID, attempt: entry.reference.attempt, reason: problem.reason))
        return
      case .refused(let problem) where problem.status == 403 && Self.keptReasons.contains(problem.reason):
        environment.logger.info("result_kept", metadata: logged(entry, reason: problem.reason))
        unsettledResults[entry.reference] = Reason(token: problem.reason)
        return
      case .refused(let problem):
        environment.logger.warning("result_refused", metadata: logged(entry, reason: problem.reason))
        try answered(entry, problem.reason)
        return
      case .heldBack:
        unsettledResults[entry.reference] = .rosterStale
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
      case .unreachable, .notSent, .heartbeat, .offer, .noOffer, .prekeyHeld:
        unsettledResults[entry.reference] = .unreachable
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
      }
    }
  }

  /// The coordinator has moved on from the attempt.
  private static let movedOnReasons: Set<String> = ["stale_attempt", "outcome_not_allowed"]

  /// Refusals for the node's own standing, which a restored grant or identity undoes: the result is kept.
  /// `stale_epoch` waits for the heartbeat to catch the roster up, after which the result is signed again.
  private static let keptReasons: Set<String> = [
    "permission_not_granted", "signer_not_active", "signer_expired", "stale_epoch",
  ]

  /// Whether a result must be signed again before it is sent: it expired, or the fleet's epoch rose past it.
  private func needsSigningAgain(_ object: Data) throws -> Bool {
    let header = try SignedObject(parsing: object).header
    return header.expiresAt <= currentTime || header.epoch < (heldRoster?.highestEpochSeen ?? 0)
  }

  /// The same result, newly signed, kept in the outbox in place of the old bytes.
  private func signAgain(_ entry: OutboxEntry) throws -> OutboxEntry {
    let result = try requestSigner.sign(
      .attemptResult,
      body: ResultBody(
        jobID: entry.reference.jobID, attempt: entry.reference.attempt, outcome: entry.outcome,
        exitCode: entry.exitCode, reason: entry.reason),
      under: heldRoster)
    try environment.database.withConnection {
      try $0.replaceResultObject(of: entry.reference, with: result.encoded)
    }
    var signed = entry
    signed.object = result.encoded
    return signed
  }

  private func logged(_ entry: OutboxEntry, reason: String) -> Logger.Metadata {
    ["job_id": "\(entry.reference.jobID)", "attempt": "\(entry.reference.attempt)", "reason": "\(reason)"]
  }

  /// Records the coordinator's answer to a result; the attempt it ends, if one was admitted, is reported.
  private func answered(_ entry: OutboxEntry, _ answer: String) throws {
    let now = currentTime
    try environment.database.withConnection { connection in
      try connection.transaction {
        try connection.markAnswered(entry.reference, answer: answer, at: now)
        for phase in [AttemptPhase.finished, .refusing]
        where try connection.move(entry.reference, from: phase, to: .reported, at: now) {
          try connection.appendEvent(at: now, .reported, reference: entry.reference, reason: answer)
        }
      }
    }
    unsettledResults[entry.reference] = nil
    if recoveredResults.remove(entry.reference) != nil { countRecovery(.deliveredResult) }
  }
}
