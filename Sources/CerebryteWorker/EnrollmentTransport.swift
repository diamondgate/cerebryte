import Foundation

/// How a worker that is not enrolled reaches the coordinator's enrollment operations and the directory
/// (docs/spec/enrollment.md, "Routing"). Nothing it carries is trusted: the device checks every answer against its
/// bundle, its reply key and the trust the response carries.
public protocol EnrollmentTransport: Sendable {
  /// Sends `call` once; ``EnrollmentAnswer/unreachable`` when no answer came back. Never retries.
  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer
}

public enum EnrollmentCall: Equatable, Sendable {
  /// The authority's identity key and newest `enrollment-prekey`.
  case authority
  /// The request's envelope, exact bytes.
  case request(Data)
  /// The response to the request with this id.
  case response(UUID)
  /// A signed `directory-request`, for the rosters.
  case directory(Data)
}

public enum EnrollmentAnswer: Equatable, Sendable {
  /// The authority's identity key, RFC 10073 encoding, and its `enrollment-prekey`, exact bytes.
  case authority(identityKey: Data, prekey: Data)
  /// The coordinator holds the request.
  case received
  /// The request is held, with no response yet.
  case waiting
  /// The `enrollment-response`, exact bytes.
  case response(Data)
  /// A directory answer's rosters.
  case rosters(DeliveredRosters)
  case refused(CoordinatorProblem)
  case unreachable
}
