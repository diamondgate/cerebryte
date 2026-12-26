import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import Foundation

/// How the worker reaches the coordinator. Every request is a signed object, so the transport carries no authority:
/// it is trusted for nothing the worker does not verify itself.
public protocol CoordinatorTransport: Sendable {
  /// Sends `request` once and returns the coordinator's answer, or ``CoordinatorAnswer/unreachable`` when none came
  /// back, or ``CoordinatorAnswer/notSent`` when none could, the connection never having been made, or
  /// ``CoordinatorAnswer/heldBack`` when it was held back for the worker's roster. Never retries: the engine decides what to send again.
  func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer

  /// Sends the request `make` signs, as ``send(_:)`` does, made only once the request can leave at once, so the time
  /// it is signed at is when its exchange begins; answers with what else `make` returned. A request `make` throws for
  /// is not sent.
  func send<Made: Sendable>(
    making make: @Sendable () async throws -> (CoordinatorRequest, Made)
  ) async throws -> (CoordinatorAnswer, Made)

  /// Readies the transport for `engine`, which calls it once as it is made, before it sends anything: a transport
  /// that carries requests in a session opens it as the engine's node, checks the coordinator against the engine's
  /// roster, and counts its sessions in the engine's metrics. It holds the engine weakly.
  func serve(_ engine: WorkerEngine)

  /// Renews the session claims travel in once it is close to the maximum age the coordinator stated, but never while
  /// a claim waits in it. The engine asks while it is not claiming, so a claim session left idle is renewed too.
  func renewClaimSession() async
}

extension CoordinatorTransport {
  /// Makes the request, then sends it: a transport that sends each request at once makes it when it leaves.
  public func send<Made: Sendable>(
    making make: @Sendable () async throws -> (CoordinatorRequest, Made)
  ) async throws -> (CoordinatorAnswer, Made) {
    let (request, made) = try await make()
    return (await send(request), made)
  }

  /// Nothing to ready: the transport opens no session.
  public func serve(_ engine: WorkerEngine) {}

  /// Nothing to renew: the transport opens no session.
  public func renewClaimSession() async {}
}

/// A signed request, exact bytes, and the operation it is for.
public enum CoordinatorRequest: Equatable, Sendable {
  case heartbeat(Data)
  case claim(Data)
  case start(Data, AttemptReference)
  case result(Data, AttemptReference)
  /// The node's signed `prekey`.
  case publishPrekey(Data)
  /// The node's signed `node-metrics`.
  case reportMetrics(Data)

  public var object: Data {
    switch self {
    case .heartbeat(let object), .claim(let object), .start(let object, _), .result(let object, _),
      .publishPrekey(let object), .reportMetrics(let object):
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
  /// A start, a result or a metrics report taken.
  case accepted
  /// A prekey publication answered with the prekey the coordinator holds for the node: the one published, or a
  /// newer one.
  case prekeyHeld(UUID)
  case refused(CoordinatorProblem)
  /// No answer: a transport error or a timeout. The request may have reached the coordinator.
  case unreachable
  /// No answer, and the request never left: the connection was not made. Nothing was carried out.
  case notSent
  /// No answer, and the request never left: held back, since no session opens while the worker's roster is past its
  /// freshness bound and the directory has answered with none fresher, or the session kept past it grew older than
  /// the worker keeps one for. Nothing was carried out, and it says nothing of whether the coordinator can be reached.
  case heldBack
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
  /// A signed `clock-reset` held for the node, exact bytes: unverified.
  public let clockReset: Data?
  /// The coordinator's times of the exchange: unverified.
  public let clock: CoordinatorTimes?
  /// The node's clock standing by the coordinator's measure: unverified, and only reported, never acted on.
  public let clockStanding: ReportedClockStanding?

  public init(
    attempts: [AttemptAnswer], maximumClaimWaitSeconds: Int64, rosters: DeliveredRosters,
    prekeyID: UUID? = nil, clockReset: Data? = nil, clock: CoordinatorTimes? = nil,
    clockStanding: ReportedClockStanding? = nil
  ) {
    self.attempts = attempts
    self.maximumClaimWaitSeconds = maximumClaimWaitSeconds
    self.rosters = rosters
    self.prekeyID = prekeyID
    self.clockReset = clockReset
    self.clock = clock
    self.clockStanding = clockStanding
  }
}

/// Where the coordinator says the node's clock stands against the offset limits it judges the node by
/// (docs/spec/time.md, "Limits"), its offset the node's clock less the coordinator's.
public struct ReportedClockStanding: Equatable, Sendable {
  public let standing: ClockStanding
  public let offsetMilliseconds: Int64?
  public let boundMilliseconds: Int64?
  public let warnMilliseconds: Int64
  public let refuseMilliseconds: Int64

  public init(
    standing: ClockStanding, offsetMilliseconds: Int64?, boundMilliseconds: Int64?, warnMilliseconds: Int64,
    refuseMilliseconds: Int64
  ) {
    self.standing = standing
    self.offsetMilliseconds = offsetMilliseconds
    self.boundMilliseconds = boundMilliseconds
    self.warnMilliseconds = warnMilliseconds
    self.refuseMilliseconds = refuseMilliseconds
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
  /// Stop it; a `canceled` stop carries the submitter's signed cancel.
  case stop(StopReason, cancel: Data?)
}

public enum StopReason: String, Equatable, Sendable {
  case superseded
  case notAssignedToNode = "not_assigned_to_node"
  case unknownAttempt = "unknown_attempt"
  case canceled
  case jobExpired = "job_expired"

  /// The coordinator took the attempt back: it records no result for it.
  var fences: Bool {
    switch self {
    case .superseded, .notAssignedToNode, .unknownAttempt: true
    case .canceled, .jobExpired: false
    }
  }
}
