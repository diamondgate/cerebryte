import CerebryteAPI
import CerebryteCore
import CerebryteProtocol
import CerebryteQueue
import Foundation
import Logging
import OpenAPIRuntime
import ServiceLifecycle

/// Implements the generated API protocol for the coordinator. Every handler maps the queue's typed
/// outcomes onto the spec's responses; refusals become a `Problem` with a stable reason.
public struct CoordinatorAPI: APIProtocol {
  /// Job specs carry their payload and rosters every identity; every other signed request is small.
  static let jobSpecBodyLimit = 1 << 20
  static let rosterBodyLimit = 1 << 20
  static let requestBodyLimit = 64 << 10
  static let defaultPageSize: Int64 = 50

  let queue: JobQueue
  let logger: Logger

  public init(queue: JobQueue, logger: Logger = Logger(label: "cerebryte-coordinator")) {
    self.queue = queue
    self.logger = logger
  }

  public func getHealth(_ input: Operations.getHealth.Input) async throws
    -> Operations.getHealth.Output
  {
    .ok(.init(body: .json(.init(status: .ok, version: CerebryteVersion.current))))
  }

  public func submitJob(_ input: Operations.submitJob.Input) async throws -> Operations.submitJob.Output {
    await respond(or: Operations.submitJob.Output.default) { () async throws(APIProblem) in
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
    await respond(or: Operations.listJobs.Output.default) { () async throws(APIProblem) in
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
    await respond(or: Operations.getJob.Output.default) { () async throws(APIProblem) in
      let principal = try RequestPrincipal.required()
      let job = try await queued { try await queue.job(input.path.jobId, for: principal) }
      return .ok(.init(body: .json(try Components.Schemas.Job(job))))
    }
  }

  public func cancelJob(_ input: Operations.cancelJob.Input) async throws -> Operations.cancelJob.Output {
    await respond(or: Operations.cancelJob.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let job = try await loggingRosterChange(of: Operations.cancelJob.id, objectType: .jobCancel) {
        () async throws(APIProblem) in
        try await queued { try await queue.cancel(object, jobID: input.path.jobId) }
      }
      return .ok(.init(body: .json(try Components.Schemas.Job(job))))
    }
  }

  public func claimJob(_ input: Operations.claimJob.Input) async throws -> Operations.claimJob.Output {
    await respond(or: Operations.claimJob.Output.default) { () async throws(APIProblem) in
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
    await respond(or: Operations.startAttempt.Output.default) { () async throws(APIProblem) in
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
    await respond(or: Operations.reportAttemptResult.Output.default) { () async throws(APIProblem) in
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
    await respond(or: Operations.reportHeartbeat.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let reply = try await loggingRosterChange(of: Operations.reportHeartbeat.id, objectType: .heartbeat) {
        () async throws(APIProblem) in
        try await carryingRosters(object) { () async throws(QueueRejection) in
          try await queue.heartbeat(object)
        }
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
              prekey_id: reply.prekeyID.map(\.lowercased)))))
    }
  }

  public func getSchedulingTuning(
    _ input: Operations.getSchedulingTuning.Input
  ) async throws -> Operations.getSchedulingTuning.Output {
    await respond(or: Operations.getSchedulingTuning.Output.default) { () async throws(APIProblem) in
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
    await respond(or: Operations.setSchedulingTuning.Output.default) { () async throws(APIProblem) in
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
  public func publishRoster(_ input: Operations.publishRoster.Input) async throws
    -> Operations.publishRoster.Output
  {
    await respond(or: Operations.publishRoster.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.rosterBodyLimit)
      let publication = try await logged("roster_publication_refused") { () async throws(APIProblem) in
        try await queued { try await queue.publishRoster(object) }
      }
      if let roster = publication.adopted {
        logger.info(
          "roster_adopted",
          metadata: [
            "version": "\(roster.rosterVersion)", "epoch": "\(roster.document.epoch)",
            "content_hash": "\(roster.contentHash.lowercaseHex)", "source": "publish",
            "development": "\(roster.acceptedUnderDevelopmentKey)",
          ])
      }
      return .ok(.init(body: .json(Components.Schemas.RosterState(publication.state))))
    }
  }

  public func publishRosterCheckpoint(
    _ input: Operations.publishRosterCheckpoint.Input
  ) async throws -> Operations.publishRosterCheckpoint.Output {
    await respond(or: Operations.publishRosterCheckpoint.Output.default) { () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let state = try await logged("roster_checkpoint_publication_refused") { () async throws(APIProblem) in
        try await queued { try await queue.publishCheckpoint(object) }
      }
      return .ok(.init(body: .json(Components.Schemas.RosterState(state))))
    }
  }
}

extension CoordinatorAPI {
  public func publishPrekey(_ input: Operations.publishPrekey.Input) async throws
    -> Operations.publishPrekey.Output
  {
    await respond(or: Operations.publishPrekey.Output.default) { () async throws(APIProblem) in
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
    await respond(or: Operations.readDirectory.Output.default) { () async throws(APIProblem) in
      let directory = try await logged("directory_request_refused") { () async throws(APIProblem) in
        let object = try await collect(input.body, upTo: Self.requestBodyLimit)
        return try await loggingRosterChange(of: Operations.readDirectory.id, objectType: .directoryRequest) {
          () async throws(APIProblem) in
          try await carryingRosters(object) { () async throws(QueueRejection) in
            try await queue.readDirectory(object)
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
      throw .refusedWithRosters(refusal, delivery)
    }
  }
}

extension UUID {
  /// The UUID as the API writes it: lowercase, with hyphens.
  var lowercased: String { uuidString.lowercased() }
}

extension CoordinatorAPI {
  /// Logs a refused publication as `message` with its reason. The queue raises only those refused after their
  /// signatures verified; this line is the trace of the rest (docs/operations.md, "Observability").
  fileprivate func logged<T>(
    _ message: Logger.Message, _ body: () async throws(APIProblem) -> T
  ) async throws(APIProblem) -> T {
    do {
      return try await body()
    } catch {
      logger.info(message, metadata: ["reason": "\(error.reason)"])
      throw error
    }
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
        .refusedWithRosters(.rosterChanged(let checked, let current), _):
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

/// Runs a handler body; a refusal becomes the operation's `default` response with a `Problem`.
private func respond<Output>(
  or problem: (Int, Components.Responses.Problem) -> Output, _ body: () async throws(APIProblem) -> Output
) async -> Output {
  do {
    return try await body()
  } catch {
    return problem(error.status, error.response)
  }
}

/// Lifts the queue's refusals into API problems. The queue throws nothing else.
private func queued<T>(_ body: () async throws -> T) async throws(APIProblem) -> T {
  do {
    return try await body()
  } catch let rejection as QueueRejection {
    throw .queue(rejection)
  } catch {
    throw .unrepresentable
  }
}

/// The exact bytes of a signed-object body, refused once it exceeds `limit`.
private func collect(_ body: Components.RequestBodies.SignedObject, upTo limit: Int) async throws(APIProblem)
  -> Data
{
  guard case .application_vnd_period_cerebryte_period_signed_hyphen_object(let stream) = body else {
    throw .unsupportedMediaType
  }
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
