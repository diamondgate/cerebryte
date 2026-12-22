import CerebryteAPI
import Foundation
import OpenAPIRuntime

/// The enrollment operations and the directory, called through any implementation of the API: the generated client
/// over HTTP, or the coordinator's own handlers in its process. Answers what the API defines; anything else throws.
package enum EnrollmentCalls {
  /// The largest `enrollment-response` read: the most the authority sends.
  package static let responseLimit = 4 << 20

  package static func answer(_ call: EnrollmentCall, from api: some APIProtocol) async throws
    -> EnrollmentAnswer
  {
    switch call {
    case .authority:
      switch try await api.getEnrollmentAuthority(.init()) {
      case .ok(let ok):
        let authority = try ok.body.json
        return .authority(
          identityKey: Data(authority.identity_key.data), prekey: Data(authority.prekey.data),
          clock: authority.clock.map(CoordinatorTimes.init))
      case .default(let status, let problem): return .refused(try CoordinatorProblem(status: status, problem))
      }
    case .request(let envelope):
      let body = Components.RequestBodies.EnrollmentRequest
        .application_vnd_period_cerebryte_period_enrollment_hyphen_request(HTTPBody(envelope))
      switch try await api.submitEnrollmentRequest(.init(body: body)) {
      case .created, .ok: return .received
      case .default(let status, let problem): return .refused(try CoordinatorProblem(status: status, problem))
      }
    case .response(let requestID):
      switch try await api.getEnrollmentResponse(
        .init(path: .init(requestId: requestID.uuidString.lowercased())))
      {
      case .ok(let ok):
        let body = try ok.body.application_vnd_period_cerebryte_period_signed_hyphen_object
        return .response(try await Data(collecting: body, upTo: responseLimit))
      case .noContent: return .waiting
      case .default(let status, let problem): return .refused(try CoordinatorProblem(status: status, problem))
      }
    case .directory(let request):
      let body = Components.RequestBodies.SignedObject
        .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(request))
      switch try await api.readDirectory(.init(body: body)) {
      case .ok(let ok):
        let directory = try ok.body.json
        return .rosters(
          DeliveredRosters(
            rosters: directory.rosters.map { Data($0.data) },
            rosterVersion: try DeliveredRosters.version(directory.roster_version),
            checkpoint: directory.roster_checkpoint.map { Data($0.data) }))
      case .default(let status, let problem): return .refused(try CoordinatorProblem(status: status, problem))
      }
    }
  }
}

extension CoordinatorProblem {
  /// The refusal a `Problem` answer carries, with the rosters a heartbeat or directory request refused after its
  /// signatures verified brings; any status below 400 the API does not define for one.
  package init(status: Int, _ response: Components.Responses.Problem) throws {
    guard status >= 400 else { throw MalformedReply.undefinedStatus(status) }
    let problem = try response.body.json
    var rosters: DeliveredRosters?
    if let delivered = problem.rosters, let version = problem.roster_version {
      rosters = DeliveredRosters(
        rosters: delivered.map { Data($0.data) }, rosterVersion: try DeliveredRosters.version(version),
        checkpoint: problem.roster_checkpoint.map { Data($0.data) })
    }
    self.init(
      status: status, reason: problem.reason, retryAfterSeconds: response.headers.Retry_hyphen_After,
      rosters: rosters, clockReset: problem.clock_reset.map { Data($0.data) },
      clock: problem.clock.map(CoordinatorTimes.init))
  }
}

extension CoordinatorTimes {
  package init(_ times: Components.Schemas.ExchangeTimes) {
    self.init(receivedAt: times.received_at_milliseconds, repliedAt: times.replied_at_milliseconds)
  }
}

extension DeliveredRosters {
  /// A roster version as the API writes it, which is never negative.
  package static func version(_ version: Int64) throws -> UInt64 {
    guard let version = UInt64(exactly: version) else { throw MalformedReply.negativeRosterVersion }
    return version
  }
}

/// A reply the API defines in shape that says nothing the device can act on.
package enum MalformedReply: Error {
  case undefinedStatus(Int)
  case negativeRosterVersion
  case stopWithoutReason
  case invalidPrekeyID
}
