import CerebryteAPI
import CerebryteJobs
import Foundation
import Logging
import OpenAPIRuntime
import Synchronization

/// The coordinator's control API, through the client generated from its OpenAPI description, over a loopback
/// address. Sends each request once: anything but an answer the API defines is ``CoordinatorAnswer/unreachable``,
/// and the engine decides what to send again.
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
      let answer = try await answer(request)
      outage.end()
      return answer
    } catch {
      // One warning per outage says why it began; the rest would only repeat it every back-off.
      logger.log(
        level: outage.begin() ? .warning : .debug, "coordinator_request_failed",
        metadata: ["error": "\(error)"])
      return .unreachable
    }
  }

  private func answer(_ request: CoordinatorRequest) async throws -> CoordinatorAnswer {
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
    }
  }

  /// A refusal, as a `Problem` with an error status; any other status the API does not define.
  private static func refused(_ status: Int, _ response: Components.Responses.Problem) throws
    -> CoordinatorAnswer
  {
    guard status >= 400 else { throw MalformedReply.undefinedStatus(status) }
    let problem = try response.body.json
    var rosters: DeliveredRosters?
    if let delivered = problem.rosters, let version = problem.roster_version {
      rosters = DeliveredRosters(
        rosters: delivered.map { Data($0.data) }, rosterVersion: try rosterVersion(version),
        checkpoint: problem.roster_checkpoint.map { Data($0.data) })
    }
    return .refused(
      CoordinatorProblem(
        status: status, reason: problem.reason, retryAfterSeconds: response.headers.Retry_hyphen_After,
        rosters: rosters))
  }

  static func prekeyID(_ id: String) throws -> UUID {
    guard let parsed = UUID(uuidString: id) else { throw MalformedReply.invalidPrekeyID }
    return parsed
  }

  static func rosterVersion(_ version: Int64) throws -> UInt64 {
    guard let version = UInt64(exactly: version) else { throw MalformedReply.negativeRosterVersion }
    return version
  }
}

extension HTTPCoordinatorTransport: EnrollmentTransport {
  /// The largest `enrollment-response` read: the most the authority sends.
  static let enrollmentResponseLimit = 4 << 20

  public func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    do {
      let answer = try await answer(call)
      outage.end()
      return answer
    } catch {
      logger.log(
        level: outage.begin() ? .warning : .debug, "coordinator_request_failed",
        metadata: ["error": "\(error)"])
      return .unreachable
    }
  }

  private func answer(_ call: EnrollmentCall) async throws -> EnrollmentAnswer {
    switch call {
    case .authority:
      switch try await client.getEnrollmentAuthority() {
      case .ok(let ok):
        let authority = try ok.body.json
        return .authority(identityKey: Data(authority.identity_key.data), prekey: Data(authority.prekey.data))
      case .default(let status, let problem): return try Self.enrollmentRefused(status, problem)
      }
    case .request(let envelope):
      let body = Components.RequestBodies.EnrollmentRequest
        .application_vnd_period_cerebryte_period_enrollment_hyphen_request(HTTPBody(envelope))
      switch try await client.submitEnrollmentRequest(body: body) {
      case .created, .ok: return .received
      case .default(let status, let problem): return try Self.enrollmentRefused(status, problem)
      }
    case .response(let requestID):
      switch try await client.getEnrollmentResponse(path: .init(requestId: requestID.uuidString.lowercased()))
      {
      case .ok(let ok):
        let body = try ok.body.application_vnd_period_cerebryte_period_signed_hyphen_object
        return .response(try await Data(collecting: body, upTo: Self.enrollmentResponseLimit))
      case .noContent: return .waiting
      case .default(let status, let problem): return try Self.enrollmentRefused(status, problem)
      }
    case .directory(let request):
      let body = Components.RequestBodies.SignedObject
        .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(request))
      switch try await client.readDirectory(body: body) {
      case .ok(let ok):
        let directory = try ok.body.json
        return .rosters(
          DeliveredRosters(
            rosters: directory.rosters.map { Data($0.data) },
            rosterVersion: try Self.rosterVersion(directory.roster_version),
            checkpoint: directory.roster_checkpoint.map { Data($0.data) }))
      case .default(let status, let problem): return try Self.enrollmentRefused(status, problem)
      }
    }
  }

  private static func enrollmentRefused(_ status: Int, _ response: Components.Responses.Problem) throws
    -> EnrollmentAnswer
  {
    guard case .refused(let problem) = try refused(status, response) else {
      throw MalformedReply.undefinedStatus(status)
    }
    return .refused(problem)
  }
}

/// A reply the API defines in shape that says nothing the worker can act on.
enum MalformedReply: Error {
  case undefinedStatus(Int)
  case negativeRosterVersion
  case stopWithoutReason
  case invalidPrekeyID
}

extension HeartbeatReply {
  fileprivate init(_ response: Components.Schemas.HeartbeatResponse) throws {
    self.init(
      attempts: try response.attempts.map(AttemptAnswer.init),
      maximumClaimWaitSeconds: response.maximum_claim_wait_seconds,
      rosters: DeliveredRosters(
        rosters: response.rosters.map { Data($0.data) },
        rosterVersion: try HTTPCoordinatorTransport.rosterVersion(response.roster_version),
        checkpoint: response.roster_checkpoint.map { Data($0.data) }),
      prekeyID: try response.prekey_id.map(HTTPCoordinatorTransport.prekeyID))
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
private final class Outage: Sendable {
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
