import CerebryteJobs
import Foundation

/// How the worker reaches the coordinator. Every request is a signed object, so the transport carries no authority:
/// it is trusted for nothing the worker does not verify itself.
public protocol CoordinatorTransport: Sendable {
  /// Sends `request` once and returns the coordinator's answer, or ``CoordinatorAnswer/unreachable`` when none came
  /// back. Never retries: the engine decides what to send again.
  func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer
}

/// A signed request, exact bytes, and the operation it is for.
public enum CoordinatorRequest: Equatable, Sendable {
  case heartbeat(Data)
  case claim(Data)
  case start(Data, AttemptReference)
  case result(Data, AttemptReference)
  /// The node's signed `prekey`.
  case publishPrekey(Data)

  public var object: Data {
    switch self {
    case .heartbeat(let object), .claim(let object), .start(let object, _), .result(let object, _),
      .publishPrekey(let object):
      object
    }
  }
}

public enum CoordinatorAnswer: Equatable, Sendable {
  case heartbeat(HeartbeatReply)
  /// A claim's offer.
  case offer(Offer)
  /// No work within a claim's wait.
  case noOffer
  /// A start or a result taken.
  case accepted
  /// A prekey publication answered with the prekey the coordinator holds for the node: the one published, or a
  /// newer one.
  case prekeyHeld(UUID)
  case refused(CoordinatorProblem)
  /// No answer: a transport error or a timeout.
  case unreachable
}

/// An offered attempt, as a claim's answer carries it. Nothing in it is trusted before the job spec verifies.
public struct Offer: Equatable, Sendable {
  public let jobID: String
  public let attempt: Int64
  /// The signed job spec, exact bytes.
  public let jobSpec: Data
  public let offerExpiresAt: Int64

  public init(jobID: String, attempt: Int64, jobSpec: Data, offerExpiresAt: Int64) {
    self.jobID = jobID
    self.attempt = attempt
    self.jobSpec = jobSpec
    self.offerExpiresAt = offerExpiresAt
  }
}

public struct HeartbeatReply: Equatable, Sendable {
  /// One answer per listed attempt, in the order listed.
  public let attempts: [AttemptAnswer]
  public let maximumClaimWaitSeconds: Int64
  public let rosters: DeliveredRosters
  /// The prekey the coordinator holds for the node; nil when it holds none.
  public let prekeyID: UUID?

  public init(
    attempts: [AttemptAnswer], maximumClaimWaitSeconds: Int64, rosters: DeliveredRosters,
    prekeyID: UUID? = nil
  ) {
    self.attempts = attempts
    self.maximumClaimWaitSeconds = maximumClaimWaitSeconds
    self.rosters = rosters
    self.prekeyID = prekeyID
  }
}

/// The coordinator's answer about one attempt a heartbeat listed.
public struct AttemptAnswer: Equatable, Sendable {
  public let reference: AttemptReference
  public let status: AttemptStatus

  public init(reference: AttemptReference, status: AttemptStatus) {
    self.reference = reference
    self.status = status
  }
}

public enum AttemptStatus: Equatable, Sendable {
  /// Run it.
  case started
  /// Never started and no longer offered: do not run it.
  case withdrawn
  /// Stop it; a `cancelled` stop carries the submitter's signed cancel.
  case stop(StopReason, cancel: Data?)
}

public enum StopReason: String, Equatable, Sendable {
  case superseded
  case notAssignedToNode = "not_assigned_to_node"
  case unknownAttempt = "unknown_attempt"
  case cancelled
  case jobExpired = "job_expired"

  /// The coordinator took the attempt back: it records no result for it.
  var fences: Bool {
    switch self {
    case .superseded, .notAssignedToNode, .unknownAttempt: true
    case .cancelled, .jobExpired: false
    }
  }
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
