import Foundation

/// How a device that is not enrolled reaches the coordinator's enrollment operations and the directory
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

/// A refusal: the HTTP status, the stable reason, and what a heartbeat refused after its signatures verified
/// carries.
public struct CoordinatorProblem: Equatable, Sendable {
  public let status: Int
  public let reason: String
  /// Seconds, on a 503.
  public let retryAfterSeconds: Int64?
  public let rosters: DeliveredRosters?

  public init(status: Int, reason: String, retryAfterSeconds: Int64? = nil, rosters: DeliveredRosters? = nil)
  {
    self.status = status
    self.reason = reason
    self.retryAfterSeconds = retryAfterSeconds
    self.rosters = rosters
  }

  /// A request checked under a roster replaced before it was applied: send the same bytes again.
  public var isRosterChanged: Bool { status == 409 && reason == "roster_changed" }

  /// Worth sending again: the coordinator is unavailable or failed, or the roster changed under the request. Any
  /// other answer is definitive.
  public var isRetryable: Bool { status >= 500 || isRosterChanged }
}

/// Rosters as a heartbeat reply, or a heartbeat refused after its signatures verified, carries them.
public struct DeliveredRosters: Equatable, Sendable {
  /// Exact signed rosters newer than the version the heartbeat was signed under, oldest first.
  public let rosters: [Data]
  /// The coordinator's current roster version.
  public let rosterVersion: UInt64
  /// The newest checkpoint naming the coordinator's current roster, exact bytes.
  public let checkpoint: Data?

  public init(rosters: [Data], rosterVersion: UInt64, checkpoint: Data?) {
    self.rosters = rosters
    self.rosterVersion = rosterVersion
    self.checkpoint = checkpoint
  }
}
