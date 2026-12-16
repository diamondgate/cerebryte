import CerebryteProtocol

/// The queue's numbers (docs/scheduling.md, docs/failure-and-retries.md). Times are in seconds.
///
/// Every value is tunable, within a hard safety range checked here. Operators will tune them within bounds set
/// at the vault console, through a presence-signed tuning object (diamondgate/cerebryte#9); until then the
/// coordinator runs with the defaults.
@dynamicMemberLookup
public struct QueuePolicy: Sendable, Equatable {
  /// The tunable values, before their safety ranges are checked.
  public struct Tuning: Sendable, Equatable {
    /// Wait before each infrastructure retry; its count is the retry limit.
    public var retryBackoff: [Int64] = [30, 120]
    /// An offer not acknowledged by `startAttempt` within this time is abandoned.
    public var offerTimeout: Int64 = 60
    /// Longest wait a claim may ask for.
    public var maximumClaimWait: Int64 = 25
    /// How often time-based changes (expiry, liveness, offer timeouts) are applied.
    public var sweepInterval: Int64 = 5
    public var nodeSuspectAfter: Int64 = 60
    public var nodeLostAfter: Int64 = 180
    /// For every submitter kind but `operator-device`, which is unlimited.
    public var queuedLimit: Int64 = 20
    public var liveAttemptLimit: Int64 = 2
    /// Claims a node may have waiting at once; a newer claim replaces the oldest.
    public var waitingClaimsPerNode: Int64 = 1
    /// Offers a node may hold without starting them; it is offered nothing more until it starts or loses one.
    public var unstartedOffersPerNode: Int64 = 4
    /// A node that let this many offers of one job lapse is never offered that job again.
    public var abandonedOffersBeforeExclusion: Int64 = 3
    /// A running attempt is overdue once it has run this long past its job's `max_runtime_seconds`.
    public var runtimeGrace: Int64 = 300

    public init() {}
  }

  private let tuning: Tuning

  /// The defaults.
  public init() { tuning = Tuning() }

  /// A tuned policy; every value must be within its safety range.
  public init(_ tuning: Tuning) throws(QueuePolicyError) {
    for (setting, value) in [
      ("offer_timeout", tuning.offerTimeout), ("maximum_claim_wait", tuning.maximumClaimWait),
      ("sweep_interval", tuning.sweepInterval), ("node_suspect_after", tuning.nodeSuspectAfter),
      ("node_lost_after", tuning.nodeLostAfter), ("queued_limit", tuning.queuedLimit),
      ("live_attempt_limit", tuning.liveAttemptLimit),
      ("waiting_claims_per_node", tuning.waitingClaimsPerNode),
      ("unstarted_offers_per_node", tuning.unstartedOffersPerNode),
      ("abandoned_offers_before_exclusion", tuning.abandonedOffersBeforeExclusion),
      ("runtime_grace", tuning.runtimeGrace),
    ] {
      try Self.check(setting, value)
    }
    guard tuning.retryBackoff.count <= Self.maximumRetries else {
      throw .outOfRange(setting: "retry_backoff_steps", allowed: 0...Int64(Self.maximumRetries))
    }
    for step in tuning.retryBackoff { try Self.check("retry_backoff", step) }
    guard tuning.nodeLostAfter > tuning.nodeSuspectAfter else { throw .lostNotAfterSuspect }
    self.tuning = tuning
  }

  public subscript<Value>(dynamicMember keyPath: KeyPath<Tuning, Value>) -> Value { tuning[keyPath: keyPath] }

  /// Hard limits no tuning may leave, by setting name. Generous, but never zero: each limit exists to bound
  /// something.
  public static let safetyRanges: [String: ClosedRange<Int64>] = [
    "retry_backoff": 1...86_400,
    "offer_timeout": 10...3_600,
    "maximum_claim_wait": 1...120,
    "sweep_interval": 1...60,
    // Never suspect before a missed heartbeat, nor lost before three.
    "node_suspect_after": (2 * heartbeatInterval)...3_600,
    "node_lost_after": (4 * heartbeatInterval)...86_400,
    "queued_limit": 1...10_000,
    "live_attempt_limit": 1...1_000,
    "waiting_claims_per_node": 1...16,
    "unstarted_offers_per_node": 1...64,
    "abandoned_offers_before_exclusion": 1...100,
    // At least a minute, so a result still in flight is not overtaken by the deadline.
    "runtime_grace": 60...86_400,
  ]

  /// How often workers send heartbeats (docs/failure-and-retries.md). The liveness ranges are set from it.
  public static let heartbeatInterval: Int64 = 15

  static let maximumRetries = 10

  private static func check(_ setting: String, _ value: Int64) throws(QueuePolicyError) {
    guard let allowed = safetyRanges[setting], allowed.contains(value) else {
      throw .outOfRange(setting: setting, allowed: safetyRanges[setting] ?? value...value)
    }
  }

  public var maximumInfrastructureRetries: Int64 { Int64(tuning.retryBackoff.count) }

  /// Most attempts one heartbeat may list. Not tunable: it bounds the work one request can cause.
  public static let maximumListedAttempts = 256

  /// Longest lifetime accepted per object type.
  public static let maximumLifetimes: [ObjectType: Int64] = [
    .jobSpec: VerifierPolicy.defaultMaximumLifetime,
    .jobCancel: 300,
    .jobClaim: 120,
    .attemptStart: 120,
    .heartbeat: 120,
    .attemptResult: 600,
  ]

  /// Audience each object type must carry: job specs and cancels address the workers that act on them;
  /// the rest address the coordinator.
  public static func audience(for type: ObjectType) -> String {
    type == .jobSpec || type == .jobCancel ? "workers" : "coordinator"
  }
}

public enum QueuePolicyError: Error, Equatable {
  case outOfRange(setting: String, allowed: ClosedRange<Int64>)
  case lostNotAfterSuspect
}
