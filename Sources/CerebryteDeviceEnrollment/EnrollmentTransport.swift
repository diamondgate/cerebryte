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
  /// The authority's identity key, RFC 10073 encoding, and its `enrollment-prekey`, exact bytes, with the
  /// coordinator's times of the exchange when it sent them: unverified.
  case authority(identityKey: Data, prekey: Data, clock: CoordinatorTimes? = nil)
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
  /// The coordinator's reason once it is one a reason can be (``ProblemReason``), and
  /// ``ProblemReason/unrecognized`` otherwise, so it is safe to log, print and use as a metric label.
  public let reason: String
  /// Seconds, on a 503.
  public let retryAfterSeconds: Int64?
  public let rosters: DeliveredRosters?
  /// A signed `clock-reset` held for the node, exact bytes, on a heartbeat refused `stale_heartbeat`: unverified.
  public let clockReset: Data?
  /// The coordinator's times of the exchange, with `rosters` on a heartbeat's refusal: unverified.
  public let clock: CoordinatorTimes?

  public init(
    status: Int, reason: String, retryAfterSeconds: Int64? = nil, rosters: DeliveredRosters? = nil,
    clockReset: Data? = nil, clock: CoordinatorTimes? = nil
  ) {
    self.status = status
    self.reason = ProblemReason.checked(reason)
    self.retryAfterSeconds = retryAfterSeconds
    self.rosters = rosters
    self.clockReset = clockReset
    self.clock = clock
  }

  /// A request checked under a roster replaced before it was applied: send the same bytes again.
  public var isRosterChanged: Bool { status == 409 && reason == "roster_changed" }

  /// Worth sending again: the coordinator is unavailable or failed, the roster changed under the request, or its
  /// signer was over its request budget (`rate_limited`, which inside a session carries no `Retry-After`). Any other
  /// answer is definitive.
  public var isRetryable: Bool {
    status >= 500 || isRosterChanged || (status == 429 && reason == "rate_limited")
  }
}

/// What a reason the coordinator sends may be before anything logs, prints or compares it: every reason the API
/// defines is lowercase snake case, so anything else, such as text with control characters or line breaks that could
/// forge a log line or drive a terminal, is not a reason.
public enum ProblemReason {
  /// Stands in for a reason that is not one.
  public static let unrecognized = "unrecognized_reason"
  /// Longer than any reason the API defines.
  public static let maximumLength = 64

  /// `reason` when it is 1 to ``maximumLength`` characters of lowercase ASCII letters, digits and underscores,
  /// starting with a letter; ``unrecognized`` otherwise.
  public static func checked(_ reason: String) -> String {
    let bytes = Array(reason.utf8)
    guard (1...maximumLength).contains(bytes.count), let first = bytes.first, isLetter(first),
      bytes.allSatisfy({ isLetter($0) || isDigit($0) || $0 == UInt8(ascii: "_") })
    else { return unrecognized }
    return reason
  }

  private static func isLetter(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
  }

  private static func isDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
  }
}

/// When the coordinator received a heartbeat, or the read of the enrollment authority, and when it replied, by its
/// raw clock, in Unix milliseconds, as its answer says: unverified, so trusted no more than the channel it came by
/// (docs/spec/time.md, "Measurement").
public struct CoordinatorTimes: Equatable, Sendable {
  public let receivedAt: Int64
  public let repliedAt: Int64

  public init(receivedAt: Int64, repliedAt: Int64) {
    self.receivedAt = receivedAt
    self.repliedAt = repliedAt
  }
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
