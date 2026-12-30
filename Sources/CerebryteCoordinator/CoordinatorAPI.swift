import CerebryteAPI
import CerebryteCore
import CerebryteEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging
import OpenAPIRuntime
import ServiceLifecycle
import Synchronization

/// Implements the generated API protocol for the coordinator. Every handler maps the queue's typed
/// outcomes onto the spec's responses; refusals become a `Problem` with a stable reason.
public struct CoordinatorAPI: APIProtocol {
  /// Job specs carry their payload and rosters every identity; every other signed request is small.
  static let jobSpecBodyLimit = 1 << 20
  static let rosterBodyLimit = 1 << 20
  static let requestBodyLimit = 64 << 10
  /// A relay admission record's body is up to 1 MiB; the signed object around it is larger.
  static let relayAdmissionBodyLimit = RelayAdmission.maximumBodySize + requestBodyLimit
  /// An enrollment response carries a roster, which is up to 1 MiB, twice encoded.
  static let enrollmentResponseBodyLimit = EnrollmentResponse.maximumCount
  static let enrollmentRequestBodyLimit = EnrollmentEnvelope.maximumCount
  static let defaultPageSize: Int64 = 50

  let queue: JobQueue
  /// The guard whose guarded time the queue judges by: while its state refuses new work, so does every operation
  /// but `getHealth`, and `publishClockReset` for a reset naming the coordinator.
  var clockGuard: ClockGuard { clock.clockGuard }
  /// The guard at work: what a reset applied here writes is logged, counted and raised through it.
  let clock: CoordinatorClock
  /// Nil when nothing serves sessions: the session operations answer `session_unavailable`. Weak, as the session
  /// service holds the handlers made of this API; the application holds it (``SessionShutdown``).
  weak var sessions: SessionService?
  /// Each identity's budgets and the cap on verifications, held here rather than through ``sessions``, so a signed
  /// request outside a session is bounded whether or not anything serves sessions.
  let limits: SignedRequestLimits
  /// Refuses outside a session each signed operation that must travel in one.
  let sessionRequirement: SessionRequirement
  /// When a refused publication or directory read is logged.
  let refusalLines: RefusalLines
  let logger: Logger

  public init(
    queue: JobQueue, clockGuard: ClockGuard, logger: Logger = Logger(label: "cerebryte-coordinator")
  ) {
    let alerts = AlertSink(metrics: queue.metrics, clock: SystemWallClock(), logger: logger)
    self.init(
      queue: queue,
      clock: CoordinatorClock(
        clockGuard: clockGuard, alerts: alerts, metrics: queue.metrics, logger: logger,
        resetAgreementMilliseconds: queue.clockOffsetLimits.refuseMilliseconds),
      sessions: nil,
      limits: SignedRequestLimits(
        settings: RateLimitSettings(), elapsed: { clockGuard.elapsed }, metrics: queue.metrics,
        alerts: alerts,
        logger: logger),
      logger: logger)
  }

  init(
    queue: JobQueue, clock: CoordinatorClock, sessions: SessionService?, limits: SignedRequestLimits,
    logger: Logger
  ) {
    self.queue = queue
    self.clock = clock
    self.sessions = sessions
    self.limits = limits
    let clockGuard = clock.clockGuard
    sessionRequirement = SessionRequirement(
      elapsed: { clockGuard.elapsed }, metrics: queue.metrics, logger: logger)
    refusalLines = RefusalLines(elapsed: { clockGuard.elapsed })
    self.logger = logger
  }

  public func getHealth(_ input: Operations.getHealth.Input) async throws
    -> Operations.getHealth.Output
  {
    .ok(.init(body: .json(.init(status: .ok, version: CerebryteVersion.current))))
  }

  public func submitJob(_ input: Operations.submitJob.Input) async throws -> Operations.submitJob.Output {
    await respond(.submitJob, or: Operations.submitJob.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.jobSpecBodyLimit)
      let outcome = try await loggingRosterChange(of: Operations.submitJob.id, objectType: .jobSpec) {
        () async throws(APIProblem) in
        do throws(APIProblem) {
          return try await queued { try await queue.submit(object) }
        } catch {
          if case .queue(.sealedPayload(let rejection)) = error {
            logger.info("submission_refused", metadata: ["reason": "\(rejection.reason)"])
          }
          throw error
        }
      }
      switch outcome {
      case .created(let job): return .created(.init(body: .json(try Components.Schemas.Job(job))))
      case .existing(let job): return .ok(.init(body: .json(try Components.Schemas.Job(job))))
      }
    }
  }

  public func listJobs(_ input: Operations.listJobs.Input) async throws -> Operations.listJobs.Output {
    await respond(.listJobs, or: Operations.listJobs.Output.default) { () async throws(APIProblem) in
      let principal = try RequestPrincipal.required()
      let query = input.query
      let page = try await queued {
        try await queue.jobs(
          for: principal, state: try query.state.map { state throws in try converted(state) },
          band: try query.band.map { band throws in try converted(band) },
          limit: Int(clamping: query.limit ?? Self.defaultPageSize), cursor: query.cursor)
      }
      return .ok(
        .init(
          body: .json(
            .init(jobs: try page.jobs.map(Components.Schemas.Job.init), next_cursor: page.nextCursor))))
    }
  }

  public func getJob(_ input: Operations.getJob.Input) async throws -> Operations.getJob.Output {
    await respond(.getJob, or: Operations.getJob.Output.default) { () async throws(APIProblem) in
      let principal = try RequestPrincipal.required()
      let job = try await queued { try await queue.job(input.path.jobId, for: principal) }
      return .ok(.init(body: .json(try Components.Schemas.Job(job))))
    }
  }

  public func cancelJob(_ input: Operations.cancelJob.Input) async throws -> Operations.cancelJob.Output {
    await respond(.cancelJob, or: Operations.cancelJob.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let job = try await loggingRosterChange(of: Operations.cancelJob.id, objectType: .jobCancel) {
        () async throws(APIProblem) in
        try await queued { try await queue.cancel(object, jobID: input.path.jobId) }
      }
      return .ok(.init(body: .json(try Components.Schemas.Job(job))))
    }
  }

  public func claimJob(_ input: Operations.claimJob.Input) async throws -> Operations.claimJob.Output {
    await respond(.claimJob, or: Operations.claimJob.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let outcome = try await loggingRosterChange(of: Operations.claimJob.id, objectType: .jobClaim) {
        () async throws(APIProblem) in
        // A waiting claim ends with no work when the coordinator stops, rather than holding the stop up.
        try await queued { [queue] in try await cancelWhenGracefulShutdown { try await queue.claim(object) } }
      }
      switch outcome {
      case .offer(let offer):
        return .ok(
          .init(
            body: .json(
              .init(
                job_id: offer.jobID, attempt: offer.attempt, job_spec: Base64EncodedData(offer.jobSpec),
                offer_expires_at: offer.offerExpiresAt))))
      case .noWork:
        return .noContent(.init())
      }
    }
  }

  public func startAttempt(_ input: Operations.startAttempt.Input) async throws
    -> Operations.startAttempt.Output
  {
    await respond(.startAttempt, or: Operations.startAttempt.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let job = try await loggingRosterChange(of: Operations.startAttempt.id, objectType: .attemptStart) {
        () async throws(APIProblem) in
        try await queued {
          try await queue.start(object, jobID: input.path.jobId, attempt: input.path.attempt)
        }
      }
      return .ok(.init(body: .json(try Components.Schemas.Job(job))))
    }
  }

  public func reportAttemptResult(
    _ input: Operations.reportAttemptResult.Input
  ) async throws -> Operations.reportAttemptResult.Output {
    await respond(.reportAttemptResult, or: Operations.reportAttemptResult.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let job = try await loggingRosterChange(
        of: Operations.reportAttemptResult.id, objectType: .attemptResult
      ) {
        () async throws(APIProblem) in
        try await queued {
          try await queue.report(object, jobID: input.path.jobId, attempt: input.path.attempt)
        }
      }
      return .ok(.init(body: .json(try Components.Schemas.Job(job))))
    }
  }

  public func reportHeartbeat(
    _ input: Operations.reportHeartbeat.Input
  ) async throws -> Operations.reportHeartbeat.Output {
    await respond(.reportHeartbeat, or: Operations.reportHeartbeat.Output.default) {
      () async throws(APIProblem) in
      // Before the body is read: the earlier the coordinator reads its clock after the heartbeat was sent, and the
      // later before its answer goes, the wider the exchange's bounds, never wrong (docs/spec/time.md, "Measurement").
      let received = clockGuard.rawReading()
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      // A recent frame of its signer's own session may count a heartbeat refused for its time toward the signer's
      // liveness, and toward nothing else: the refusal is answered as ever (docs/spec/job-queue.md, "Node liveness").
      let recentFrame = RequestPrincipal.recentFrame
      let reply = try await loggingRosterChange(of: Operations.reportHeartbeat.id, objectType: .heartbeat) {
        () async throws(APIProblem) in
        try await timed(from: received) { () async throws(APIProblem) in
          try await carryingRosters(object) { () async throws(QueueRejection) in
            try await queue.heartbeat(object, inRecentFrameOf: recentFrame)
          }
        }
      }
      let times = ExchangeTimes(received: received, repliedAt: clockGuard.elapsed)
      // The heartbeat's own listed offers were answered under the standing before its reading.
      if let moved = queue.clockOffsets.exchanged(
        by: reply.node, reporting: reply.clock, receivedAt: times.receivedAt, repliedAt: times.repliedAt,
        at: received.elapsed, limits: reply.clockLimits)
      {
        await queue.clockStandingChanged(moved)
      }
      return .ok(
        .init(
          body: .json(
            .init(
              attempts: try reply.attempts.map(Components.Schemas.AttemptReply.init),
              maximum_claim_wait_seconds: reply.maximumClaimWait,
              rosters: reply.roster.rosters.map(Base64EncodedData.init),
              roster_version: Int64(clamping: reply.roster.rosterVersion),
              roster_checkpoint: reply.roster.checkpoint.map(Base64EncodedData.init),
              prekey_id: reply.prekeyID.map(\.lowercased),
              clock_reset: reply.clockReset.map(Base64EncodedData.init),
              clock: Components.Schemas.ExchangeTimes(times),
              clock_standing: try queue.clockOffsets.standing(of: reply.node).map {
                standing throws(APIProblem) in
                try Components.Schemas.ClockStanding(
                  standing, figures: queue.clockOffsets.figures(of: reply.node), limits: reply.clockLimits)
              }))))
    }
  }

  public func reportNodeMetrics(
    _ input: Operations.reportNodeMetrics.Input
  ) async throws -> Operations.reportNodeMetrics.Output {
    await respond(.reportNodeMetrics, or: Operations.reportNodeMetrics.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      try await loggingRosterChange(of: Operations.reportNodeMetrics.id, objectType: .nodeMetrics) {
        () async throws(APIProblem) in
        try await queued { try await queue.reportNodeMetrics(object) }
      }
      return .noContent(.init())
    }
  }

  public func getSchedulingTuning(
    _ input: Operations.getSchedulingTuning.Input
  ) async throws -> Operations.getSchedulingTuning.Output {
    await respond(.getSchedulingTuning, or: Operations.getSchedulingTuning.Output.default) {
      () async throws(APIProblem) in
      let principal = try RequestPrincipal.required()
      let state = try await loggingRosterChange(of: Operations.getSchedulingTuning.id, objectType: nil) {
        () async throws(APIProblem) in
        try await queued { try await queue.schedulingState(for: principal) }
      }
      return .ok(.init(body: .json(Components.Schemas.SchedulingPolicy(state))))
    }
  }

  public func setSchedulingTuning(
    _ input: Operations.setSchedulingTuning.Input
  ) async throws -> Operations.setSchedulingTuning.Output {
    await respond(.setSchedulingTuning, or: Operations.setSchedulingTuning.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let state = try await loggingRosterChange(
        of: Operations.setSchedulingTuning.id, objectType: .schedulingTuning
      ) {
        () async throws(APIProblem) in
        try await queued { try await queue.tune(object) }
      }
      return .ok(.init(body: .json(Components.Schemas.SchedulingPolicy(state))))
    }
  }
}

extension CoordinatorAPI {
  public func getMetrics(_ input: Operations.getMetrics.Input) async throws -> Operations.getMetrics.Output {
    await respond(.getMetrics, or: Operations.getMetrics.Output.default) { () async throws(APIProblem) in
      try await countingRead(.getMetrics) { () async throws(APIProblem) in
        .ok(.init(body: .json(try Components.Schemas.MetricsSnapshot(try await metricsSnapshot()))))
      }
    }
  }

  public func getMetricsText(
    _ input: Operations.getMetricsText.Input
  ) async throws -> Operations.getMetricsText.Output {
    await respond(.getMetricsText, or: Operations.getMetricsText.Output.default) {
      () async throws(APIProblem) in
      try await countingRead(.getMetricsText) { () async throws(APIProblem) in
        .ok(
          .init(
            body: .plainText(
              HTTPBody(PrometheusTextEncoder.encode(queue.textSnapshot(of: try await metricsSnapshot()))))))
      }
    }
  }

  public func getNodeMetricsReport(
    _ input: Operations.getNodeMetricsReport.Input
  ) async throws -> Operations.getNodeMetricsReport.Output {
    await respond(.getNodeMetricsReport, or: Operations.getNodeMetricsReport.Output.default) {
      () async throws(APIProblem) in
      try await countingRead(.getNodeMetricsReport) { () async throws(APIProblem) in
        let principal = try RequestPrincipal.required()
        let node = input.path.nodeId
        let report = try await queued { try await queue.nodeMetricsReport(of: node, for: principal) }
        return .ok(
          .init(body: .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(report))))
      }
    }
  }

  /// The registry as it is now, collected at raw time, for the session's peer if its grants let it read it.
  private func metricsSnapshot() async throws(APIProblem) -> MetricsSnapshot {
    let principal = try RequestPrincipal.required()
    let collectedAt = clockGuard.rawClock.now().timeIntervalSince1970
    return try await queued { try await queue.metricsSnapshot(for: principal, collectedAt: collectedAt) }
  }

  /// Runs a metrics read that passed the clock's gate, counting it in `metrics_reads_total` as answered or refused.
  /// A read the clock refuses never gets here: `clock_work_refused_total` alone counts it.
  private func countingRead<Output>(
    _ operation: OperationLabel, _ body: () async throws(APIProblem) -> Output
  ) async throws(APIProblem) -> Output {
    do {
      let output = try await body()
      countMetricsRead(operation, .accepted)
      return output
    } catch {
      countMetricsRead(operation, .refused)
      throw error
    }
  }

  private func countMetricsRead(_ operation: OperationLabel, _ result: HandlingResult) {
    queue.metrics.increment(
      MetricCatalog.metricsReadsTotal, labels: [LabelValue(operation), LabelValue(result)])
  }
}

extension CoordinatorAPI {
  /// What a signed request is admitted by: the limits outside a session; nil inside one, whose request was charged
  /// and whose peer authenticated.
  var admission: SignedRequestLimits? { RequestPrincipal.current == nil ? limits : nil }

  public func publishRoster(_ input: Operations.publishRoster.Input) async throws
    -> Operations.publishRoster.Output
  {
    await respond(.publishRoster, or: Operations.publishRoster.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.rosterBodyLimit)
      let publication = try await loggedOnceAMinute("roster_publication_refused") {
        () async throws(APIProblem) in
        try await queued { try await queue.publishRoster(object, outsideASession: admission) }
      }
      if let roster = publication.adopted {
        logger.info(
          "roster_adopted",
          metadata: [
            "version": "\(roster.rosterVersion)", "epoch": "\(roster.document.epoch)",
            "content_hash": "\(roster.contentHash.lowercaseHex)", "source": "publish",
            "development": "\(roster.acceptedUnderDevelopmentKey)",
          ])
        // Sessions whose peer's entry or the epoch this roster changed end now, not at their next frame, as do the
        // links of gateways it changed.
        sessions?.rosterAdopted()
      }
      return .ok(.init(body: .json(Components.Schemas.RosterState(publication.state))))
    }
  }

  public func publishRosterCheckpoint(
    _ input: Operations.publishRosterCheckpoint.Input
  ) async throws -> Operations.publishRosterCheckpoint.Output {
    await respond(.publishRosterCheckpoint, or: Operations.publishRosterCheckpoint.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let state = try await loggedOnceAMinute("roster_checkpoint_publication_refused") {
        () async throws(APIProblem) in
        try await queued { try await queue.publishCheckpoint(object, outsideASession: admission) }
      }
      return .ok(.init(body: .json(Components.Schemas.RosterState(state))))
    }
  }
}

extension CoordinatorAPI {
  public func publishPrekey(_ input: Operations.publishPrekey.Input) async throws
    -> Operations.publishPrekey.Output
  {
    await respond(.publishPrekey, or: Operations.publishPrekey.Output.default) {
      () async throws(APIProblem) in
      let publication = try await logged("prekey_publication_refused") { () async throws(APIProblem) in
        let object = try await collect(input.body, upTo: Self.requestBodyLimit)
        return try await loggingRosterChange(of: Operations.publishPrekey.id, objectType: .prekey) {
          () async throws(APIProblem) in
          try await queued { try await queue.publishPrekey(object) }
        }
      }
      let held = publication.held
      logger.info(
        "prekey_published",
        metadata: [
          "node_id": "\(held.node)", "prekey_id": "\(publication.published.lowercased)",
          "held_prekey_id": "\(held.prekeyID.lowercased)", "expires_at": "\(held.expiresAt)",
        ])
      return .ok(
        .init(
          body: .json(
            .init(node_id: held.node, prekey_id: held.prekeyID.lowercased, expires_at: held.expiresAt))))
    }
  }
}

extension CoordinatorAPI {
  public func readDirectory(_ input: Operations.readDirectory.Input) async throws
    -> Operations.readDirectory.Output
  {
    await respond(.readDirectory, or: Operations.readDirectory.Output.default) {
      () async throws(APIProblem) in
      let directory = try await loggedOnceAMinute("directory_request_refused") {
        () async throws(APIProblem) in
        let object = try await collect(input.body, upTo: Self.requestBodyLimit)
        return try await loggingRosterChange(of: Operations.readDirectory.id, objectType: .directoryRequest) {
          () async throws(APIProblem) in
          try await carryingRosters(object) { () async throws(QueueRejection) in
            try await queue.readDirectory(object, outsideASession: admission)
          }
        }
      }
      return .ok(
        .init(
          body: .json(
            .init(
              rosters: directory.roster.rosters.map(Base64EncodedData.init),
              roster_version: Int64(clamping: directory.roster.rosterVersion),
              roster_checkpoint: directory.roster.checkpoint.map(Base64EncodedData.init),
              prekeys: directory.prekeys.map { Base64EncodedData($0.encoded) }))))
    }
  }

  /// Runs `body` for the signed `object`; a refusal after its signatures verified carries the rosters the reply
  /// would have, when the queue says it does.
  fileprivate func carryingRosters<T>(
    _ object: Data, _ body: () async throws(QueueRejection) -> T
  ) async throws(APIProblem) -> T {
    do throws(QueueRejection) {
      return try await body()
    } catch {
      let refusal = await queue.refusal(forRefused: object, error)
      guard let delivery = await queue.delivery(forRefused: object, refusal) else {
        throw .queue(refusal)
      }
      throw .refusedWithRosters(
        refusal, delivery, clockReset: await queue.clockReset(forRefused: object, refusal))
    }
  }

  /// Runs `body` for a heartbeat received at `received`; a refusal that carries rosters carries the times of the
  /// exchange too, so a node refused for its clock can still measure it.
  fileprivate func timed<T>(
    from received: RawReading, _ body: () async throws(APIProblem) -> T
  ) async throws(APIProblem) -> T {
    do {
      return try await body()
    } catch {
      guard case .refusedWithRosters(let refusal, let delivery, let clockReset, _) = error else {
        throw error
      }
      throw .refusedWithRosters(
        refusal, delivery, clockReset: clockReset,
        clock: ExchangeTimes(received: received, repliedAt: clockGuard.elapsed))
    }
  }
}

/// When the coordinator received a heartbeat and when it replied, by its raw clock, in Unix milliseconds: the reply
/// is the receipt plus what the monotonic clock measured since, so a step of the system clock between does not move
/// it.
struct ExchangeTimes: Equatable, Sendable {
  let receivedAt: Int64
  let repliedAt: Int64

  /// - Parameter repliedAt: the monotonic clock's reading as the coordinator replies.
  init(received: RawReading, repliedAt elapsed: Duration) {
    receivedAt = received.milliseconds
    repliedAt = received.milliseconds(at: elapsed)
  }
}

extension Components.Schemas.ClockStanding {
  init(_ standing: ClockStanding, figures: ClockOffsetFigures?, limits: ClockOffsetLimits) throws(APIProblem)
  {
    guard let standing = standingPayload(rawValue: standing.rawValue) else { throw .unrepresentable }
    self.init(
      standing: standing, offset_milliseconds: figures?.offsetMilliseconds,
      bound_milliseconds: figures?.boundMilliseconds, warn_milliseconds: limits.warnMilliseconds,
      refuse_milliseconds: limits.refuseMilliseconds)
  }
}

extension Components.Schemas.ExchangeTimes {
  init(_ times: ExchangeTimes) {
    self.init(received_at_milliseconds: times.receivedAt, replied_at_milliseconds: times.repliedAt)
  }
}

extension UUID {
  /// The UUID as the API writes it: lowercase, with hyphens.
  var lowercased: String { uuidString.lowercased() }

  /// The UUID a path names, written as the API writes it; nil for any other spelling.
  init?(path: String) {
    guard let uuid = UUID(uuidString: path), uuid.lowercased == path else { return nil }
    self = uuid
  }
}

extension CoordinatorAPI {
  public func getEnrollmentAuthority(
    _ input: Operations.getEnrollmentAuthority.Input
  ) async throws -> Operations.getEnrollmentAuthority.Output {
    await respond(.getEnrollmentAuthority, or: Operations.getEnrollmentAuthority.Output.default) {
      () async throws(APIProblem) in
      // The device measures its clock from these times before it sends anything (docs/spec/time.md, "Enrollment").
      let received = clockGuard.rawReading()
      guard let authority = try await queued({ try await queue.enrollmentAuthority() }) else {
        throw .queue(.notFound)
      }
      return .ok(
        .init(
          body: .json(
            .init(
              identity_key: Base64EncodedData(authority.identityKey),
              prekey: Base64EncodedData(authority.prekey),
              clock: Components.Schemas.ExchangeTimes(
                ExchangeTimes(received: received, repliedAt: clockGuard.elapsed))))))
    }
  }

  public func publishEnrollmentPrekey(
    _ input: Operations.publishEnrollmentPrekey.Input
  ) async throws -> Operations.publishEnrollmentPrekey.Output {
    await respond(.publishEnrollmentPrekey, or: Operations.publishEnrollmentPrekey.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let held = try await loggingRosterChange(
        of: Operations.publishEnrollmentPrekey.id, objectType: .enrollmentPrekey
      ) { () async throws(APIProblem) in
        try await queued { try await queue.publishEnrollmentPrekey(object, outsideASession: admission) }
      }
      return .ok(.init(body: .json(.init(prekey_id: held.prekeyID.lowercased, expires_at: held.expiresAt))))
    }
  }

  public func openEnrollmentToken(
    _ input: Operations.openEnrollmentToken.Input
  ) async throws -> Operations.openEnrollmentToken.Output {
    await respond(.openEnrollmentToken, or: Operations.openEnrollmentToken.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      guard let tokenID = UUID(path: input.path.tokenId) else { throw .queue(.pathBodyMismatch) }
      let slot = try await loggingRosterChange(
        of: Operations.openEnrollmentToken.id, objectType: .enrollmentToken
      ) {
        () async throws(APIProblem) in
        try await queued {
          try await queue.openEnrollmentToken(object, tokenID: tokenID, outsideASession: admission)
        }
      }
      if slot.opened {
        logger.info(
          "enrollment_token_opened",
          metadata: ["token_id": "\(slot.tokenID.lowercased)", "expires_at": "\(slot.expiresAt)"])
      }
      return .ok(.init(body: .json(.init(token_id: slot.tokenID.lowercased, expires_at: slot.expiresAt))))
    }
  }

  public func submitEnrollmentRequest(
    _ input: Operations.submitEnrollmentRequest.Input
  ) async throws -> Operations.submitEnrollmentRequest.Output {
    await respond(.submitEnrollmentRequest, or: Operations.submitEnrollmentRequest.Output.default) {
      () async throws(APIProblem) in
      let receipt = try await loggedEnrollmentRefusal { () async throws(APIProblem) in
        guard case .application_vnd_period_cerebryte_period_enrollment_hyphen_request(let stream) = input.body
        else { throw .unsupportedMediaType }
        let envelope = try await collect(stream, upTo: Self.enrollmentRequestBodyLimit)
        return try await queued { try await queue.submitEnrollmentRequest(envelope) }
      }
      let body = Components.Schemas.EnrollmentReceipt(request_id: receipt.requestID.lowercased)
      guard receipt.received else { return .ok(.init(body: .json(body))) }
      logger.info(
        "enrollment_request_received",
        metadata: [
          "token_id": "\(receipt.tokenID.lowercased)", "request_id": "\(receipt.requestID.lowercased)",
        ])
      return .created(.init(body: .json(body)))
    }
  }

  public func listPendingEnrollmentRequests(
    _ input: Operations.listPendingEnrollmentRequests.Input
  ) async throws -> Operations.listPendingEnrollmentRequests.Output {
    await respond(.listPendingEnrollmentRequests, or: Operations.listPendingEnrollmentRequests.Output.default)
    {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let pending = try await loggingRosterChange(
        of: Operations.listPendingEnrollmentRequests.id, objectType: .enrollmentPending
      ) { () async throws(APIProblem) in
        try await queued { try await queue.pendingEnrollmentRequests(object, outsideASession: admission) }
      }
      return .ok(.init(body: .json(.init(requests: pending.map { Base64EncodedData($0.envelope) }))))
    }
  }

  public func storeEnrollmentResponse(
    _ input: Operations.storeEnrollmentResponse.Input
  ) async throws -> Operations.storeEnrollmentResponse.Output {
    await respond(.storeEnrollmentResponse, or: Operations.storeEnrollmentResponse.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.enrollmentResponseBodyLimit)
      guard let requestID = UUID(path: input.path.requestId) else { throw .queue(.notFound) }
      let storage = try await loggingRosterChange(
        of: Operations.storeEnrollmentResponse.id, objectType: .enrollmentResponse
      ) { () async throws(APIProblem) in
        try await queued {
          try await queue.storeEnrollmentResponse(object, requestID: requestID, outsideASession: admission)
        }
      }
      if storage.stored {
        logger.info("enrollment_response_stored", metadata: ["request_id": "\(requestID.lowercased)"])
      }
      return .ok(.init(body: .json(.init(request_id: requestID.lowercased))))
    }
  }

  public func getEnrollmentResponse(
    _ input: Operations.getEnrollmentResponse.Input
  ) async throws -> Operations.getEnrollmentResponse.Output {
    await respond(.getEnrollmentResponse, or: Operations.getEnrollmentResponse.Output.default) {
      () async throws(APIProblem) in
      guard let requestID = UUID(path: input.path.requestId) else { throw .queue(.notFound) }
      switch try await queued({ try await queue.enrollmentResponse(requestID) }) {
      case .waiting:
        return .noContent(.init())
      case .ready(let response):
        return .ok(
          .init(body: .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(response))))
      }
    }
  }
}

extension CoordinatorAPI {
  /// Logs a refused enrollment request as `enrollment_request_refused`, once per reason per window, with the count
  /// not logged since: anyone may send one, as often as they like.
  fileprivate func loggedEnrollmentRefusal<T>(
    _ body: () async throws(APIProblem) -> T
  ) async throws(APIProblem) -> T {
    do {
      return try await body()
    } catch {
      if let suppressed = queue.enrollmentRefusalToLog(error.reason) {
        logger.info(
          "enrollment_request_refused",
          metadata: ["reason": "\(error.reason)", "suppressed": "\(suppressed)"])
      }
      throw error
    }
  }

  /// Logs a refused publication as `message` with its reason. The queue raises only those refused after their
  /// signatures verified; this line is the trace of the rest (docs/operations.md, "Observability").
  fileprivate func logged<T>(
    _ message: Logger.Message, _ body: () async throws(APIProblem) -> T
  ) async throws(APIProblem) -> T {
    do {
      return try await body()
    } catch {
      if !Self.loggedWhereRefused.contains(error.reason) {
        logger.info(message, metadata: ["reason": "\(error.reason)"])
      }
      throw error
    }
  }

  /// Logs a refusal as ``logged(_:_:)`` does, but at most once a minute per reason, with `suppressed`, the refusals
  /// for it not logged since: for what anyone who reaches the listener can send, as often as they like.
  func loggedOnceAMinute<T>(
    _ message: Logger.Message, _ body: () async throws(APIProblem) -> T
  ) async throws(APIProblem) -> T {
    do {
      return try await body()
    } catch {
      if !Self.loggedWhereRefused.contains(error.reason),
        let suppressed = refusalLines.admit("\(message)", reason: error.reason)
      {
        logger.info(message, metadata: ["reason": "\(error.reason)", "suppressed": "\(suppressed)"])
      }
      throw error
    }
  }

  /// Refusals logged once a minute where they are made (docs/operations.md, "Rate limits"): a line for each here
  /// would be one for every request of the flood they refuse.
  private static let loggedWhereRefused: Set<String> = [
    QueueRejection.rateLimited(retryAfterSeconds: 0).reason, QueueRejection.verificationBusy.reason,
  ]
}

extension CoordinatorAPI {
  /// Runs `operation`'s handler body; a refusal becomes the operation's `default` response with a `Problem`. Each
  /// refusal the queue made is counted once, in `queue_rejections_total`.
  ///
  /// - Parameter gatedByClock: false only for `publishClockReset`, which refuses for the clock itself every reset
  ///   but one naming the coordinator.
  func respond<Output>(
    _ operation: OperationLabel, or problem: (Int, Components.Responses.Problem) -> Output,
    gatedByClock: Bool = true, _ body: () async throws(APIProblem) -> Output
  ) async -> Output {
    // From the operation, before its body is read, and before the clock: what its origin may not ask is never
    // answered, and outside a session, what only a session carries is never answered, whatever the clock.
    if let refusal = sessionRequirement.transportRefusal(of: operation) {
      return problem(refusal.status, refusal.response)
    }
    if let refusal = sessionRequirement.refusal(of: operation) {
      return problem(refusal.status, refusal.response)
    }
    // Nothing is judged, recorded or answered against a clock the guard does not trust (docs/spec/time.md,
    // "States"): the client waits, as for an unavailable store.
    if gatedByClock, let refusal = clockRefusal(of: operation) {
      return problem(refusal.status, refusal.response)
    }
    do {
      return try await body()
    } catch {
      switch error {
      case .queue(let rejection), .refusedWithRosters(let rejection, _, _, _):
        queue.metrics.increment(
          MetricCatalog.queueRejectionsTotal,
          labels: [LabelValue(operation), LabelValue(Reason(token: rejection.reason))])
      default:
        break
      }
      return problem(error.status, error.response)
    }
  }
}

extension CoordinatorAPI {
  /// The refusal of `operation` while the clock refuses new work, counted; nil while it takes work.
  func clockRefusal(of operation: OperationLabel) -> APIProblem? {
    guard let reason = clockGuard.status.state.refusalReason else { return nil }
    queue.metrics.increment(MetricCatalog.clockWorkRefusedTotal, labels: [LabelValue(operation)])
    // A hello refused here never reaches the session table, which counts every other.
    if operation == .openSession {
      queue.metrics.increment(MetricCatalog.handshakesTotal, labels: [LabelValue(HandshakeResult.refused)])
    }
    return .clockRefused(reason: reason)
  }
}

extension CoordinatorAPI {
  /// Logs a request refused because a roster was adopted between its check and its turn in the queue, with
  /// `operation`, its signed object's type (`none` for a read) and both roster versions (docs/operations.md,
  /// "Observability"). The client sends it again.
  func loggingRosterChange<T>(
    of operation: String, objectType: ObjectType?, _ body: () async throws(APIProblem) -> T
  ) async throws(APIProblem) -> T {
    do {
      return try await body()
    } catch {
      switch error {
      case .queue(.rosterChanged(let checked, let current)),
        .refusedWithRosters(.rosterChanged(let checked, let current), _, _, _):
        logger.info(
          "request_refused_roster_changed",
          metadata: [
            "operation": "\(operation)", "object_type": "\(objectType?.name ?? "none")",
            "checked_version": "\(checked)", "current_version": "\(current)",
          ])
      default:
        break
      }
      throw error
    }
  }
}

/// When a refused publication or directory read is logged: at most once a minute per line and reason. The reasons are
/// a fixed set, so what is kept is bounded by itself.
final class RefusalLines: Sendable {
  /// Seconds between two lines of one reason.
  static let windowSeconds: Int64 = 60

  private let lines = Mutex(EventWindow(seconds: RefusalLines.windowSeconds))
  /// Monotonic time, which a step of the system clock does not move.
  private let elapsed: @Sendable () -> Duration

  init(elapsed: @escaping @Sendable () -> Duration) {
    self.elapsed = elapsed
  }

  /// The refusals of `message` for `reason` not logged since its last line, when this one is logged; nil when it is
  /// not.
  func admit(_ message: String, reason: String) -> Int? {
    let seconds = elapsed().components.seconds
    return lines.withLock { $0.admit("\(message) \(reason)", at: seconds) }
  }
}

/// Lifts the queue's refusals into API problems. The queue throws nothing else.
func queued<T>(_ body: () async throws -> T) async throws(APIProblem) -> T {
  do {
    return try await body()
  } catch let rejection as QueueRejection {
    throw .queue(rejection)
  } catch {
    throw .unrepresentable
  }
}

/// The exact bytes of a signed-object body, refused once it exceeds `limit`.
func collect(_ body: Components.RequestBodies.SignedObject, upTo limit: Int) async throws(APIProblem)
  -> Data
{
  guard case .application_vnd_period_cerebryte_period_signed_hyphen_object(let stream) = body else {
    throw .unsupportedMediaType
  }
  return try await collect(stream, upTo: limit)
}

/// The exact bytes of a body, refused once they exceed `limit`.
func collect(_ stream: HTTPBody, upTo limit: Int) async throws(APIProblem) -> Data {
  var bytes = Data()
  do {
    for try await chunk in stream {
      guard bytes.count + chunk.count <= limit else { throw APIProblem.bodyTooLarge }
      bytes.append(contentsOf: chunk)
    }
  } catch let problem as APIProblem {
    throw problem
  } catch {
    throw .bodyUnreadable
  }
  return bytes
}
