import CerebryteAPI
import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import Foundation
import Logging
import OpenAPIRuntime
import Synchronization

/// The coordinator's control API outside a session, through the client generated from its OpenAPI description: the
/// worker's claims and its enrollment (docs/spec/worker.md, "Sessions"). Sends each request once: anything but an
/// answer the API defines is ``CoordinatorAnswer/unreachable``, or ``CoordinatorAnswer/notSent`` when the connection
/// was never made, and the engine decides what to send again.
public struct HTTPCoordinatorTransport: CoordinatorTransport {
  private let client: Client
  private let logger: Logger
  private let outage = Outage()

  /// - Parameter claimWaitMaximumSeconds: the longest claim wait the worker asks for, which a request outlasts.
  public init(
    address: CoordinatorAddress, claimWaitMaximumSeconds: Int64,
    logger: Logger = Logger(label: "cerebryte-worker")
  ) {
    self.init(
      address: address, configuration: .ephemeral, claimWaitMaximumSeconds: claimWaitMaximumSeconds,
      logger: logger)
  }

  init(
    address: CoordinatorAddress, configuration: URLSessionConfiguration, claimWaitMaximumSeconds: Int64,
    logger: Logger = Logger(label: "cerebryte-worker")
  ) {
    client = Client(
      serverURL: address.url,
      transport: URLSessionClientTransport(
        configuration: configuration, claimWaitMaximumSeconds: claimWaitMaximumSeconds))
    self.logger = logger
  }

  public func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer {
    do {
      let answer = try await Self.answer(request, from: client)
      outage.end()
      return answer
    } catch {
      // One warning per outage says why it began; the rest would only repeat it every back-off.
      logger.log(
        level: outage.begin() ? .warning : .debug, "coordinator_request_failed",
        metadata: ["error": "\(error)"])
      return RequestNotSent.caused(error) ? .notSent : .unreachable
    }
  }

  /// What `client` answers `request` with, as the API defines it: thrown for anything else. The same over HTTP and
  /// inside a session.
  static func answer(_ request: CoordinatorRequest, from client: some APIProtocol) async throws
    -> CoordinatorAnswer
  {
    let body = Components.RequestBodies.SignedObject
      .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(request.object))
    switch request {
    case .heartbeat:
      switch try await client.reportHeartbeat(body: body) {
      case .ok(let ok): return .heartbeat(try HeartbeatReply(try ok.body.json))
      case .default(let status, let problem): return try Self.refused(status, problem)
      }
    case .claim:
      switch try await client.claimJob(body: body) {
      case .ok(let ok): return .offer(Offer(try ok.body.json))
      case .noContent: return .noOffer
      case .default(let status, let problem): return try Self.refused(status, problem)
      }
    case .start(_, let reference):
      switch try await client.startAttempt(path: .init(reference), body: body) {
      case .ok: return .accepted
      case .default(let status, let problem): return try Self.refused(status, problem)
      }
    case .result(_, let reference):
      switch try await client.reportAttemptResult(path: .init(reference), body: body) {
      case .ok: return .accepted
      case .default(let status, let problem): return try Self.refused(status, problem)
      }
    case .publishPrekey:
      switch try await client.publishPrekey(body: body) {
      case .ok(let ok): return .prekeyHeld(try Self.prekeyID(try ok.body.json.prekey_id))
      case .default(let status, let problem): return try Self.refused(status, problem)
      }
    case .reportMetrics:
      switch try await client.reportNodeMetrics(body: body) {
      case .noContent: return .accepted
      case .default(let status, let problem): return try Self.refused(status, problem)
      }
    }
  }

  /// A refusal, as a `Problem` with an error status; any other status the API does not define.
  private static func refused(_ status: Int, _ response: Components.Responses.Problem) throws
    -> CoordinatorAnswer
  {
    .refused(try CoordinatorProblem(status: status, response))
  }

  static func prekeyID(_ id: String) throws -> UUID {
    guard let parsed = UUID(uuidString: id) else { throw MalformedReply.invalidPrekeyID }
    return parsed
  }
}

extension HTTPCoordinatorTransport: EnrollmentTransport {
  public func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    do {
      let answer = try await EnrollmentCalls.answer(call, from: client)
      outage.end()
      return answer
    } catch {
      logger.log(
        level: outage.begin() ? .warning : .debug, "coordinator_request_failed",
        metadata: ["error": "\(error)"])
      return .unreachable
    }
  }
}

extension HeartbeatReply {
  fileprivate init(_ response: Components.Schemas.HeartbeatResponse) throws {
    self.init(
      attempts: try response.attempts.map(AttemptAnswer.init),
      maximumClaimWaitSeconds: response.maximum_claim_wait_seconds,
      rosters: DeliveredRosters(
        rosters: response.rosters.map { Data($0.data) },
        rosterVersion: try DeliveredRosters.version(response.roster_version),
        checkpoint: response.roster_checkpoint.map { Data($0.data) }),
      prekeyID: try response.prekey_id.map(HTTPCoordinatorTransport.prekeyID),
      clockReset: response.clock_reset.map { Data($0.data) },
      clock: response.clock.map(CoordinatorTimes.init),
      clockStanding: response.clock_standing.map(ReportedClockStanding.init))
  }
}

extension ReportedClockStanding {
  fileprivate init(_ reported: Components.Schemas.ClockStanding) {
    let standing: ClockStanding =
      switch reported.standing {
      case .unmeasured: .unmeasured
      case .ok: .ok
      case .warning: .warning
      case .refused: .refused
      }
    self.init(
      standing: standing, offsetMilliseconds: reported.offset_milliseconds,
      boundMilliseconds: reported.bound_milliseconds, warnMilliseconds: reported.warn_milliseconds,
      refuseMilliseconds: reported.refuse_milliseconds)
  }
}

extension AttemptAnswer {
  fileprivate init(_ reply: Components.Schemas.AttemptReply) throws {
    let status: AttemptStatus
    switch reply.status {
    case .started: status = .started
    case .withdrawn: status = .withdrawn
    case .stop:
      guard let reason = reply.reason.flatMap({ StopReason(rawValue: $0.rawValue) }) else {
        throw MalformedReply.stopWithoutReason
      }
      status = .stop(reason, cancel: reply.cancel_object.map { Data($0.data) })
    }
    self.init(reference: AttemptReference(jobID: reply.job_id, attempt: reply.attempt), status: status)
  }
}

extension Offer {
  fileprivate init(_ assignment: Components.Schemas.Assignment) {
    self.init(
      jobID: assignment.job_id, attempt: assignment.attempt, jobSpec: Data(assignment.job_spec.data),
      offerExpiresAt: assignment.offer_expires_at)
  }
}

extension Operations.startAttempt.Input.Path {
  fileprivate init(_ reference: AttemptReference) {
    self.init(jobId: reference.jobID, attempt: reference.attempt)
  }
}

extension Operations.reportAttemptResult.Input.Path {
  fileprivate init(_ reference: AttemptReference) {
    self.init(jobId: reference.jobID, attempt: reference.attempt)
  }
}

/// Whether the coordinator's last request went unanswered, shared by every request.
final class Outage: Sendable {
  private let unanswered = Mutex(false)

  /// Marks a request unanswered; true for the first since the coordinator last answered.
  func begin() -> Bool {
    unanswered.withLock { unanswered in
      defer { unanswered = true }
      return !unanswered
    }
  }

  func end() { unanswered.withLock { $0 = false } }
}
