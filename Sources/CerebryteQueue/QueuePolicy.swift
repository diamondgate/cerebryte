import CerebryteProtocol

/// The queue's numbers (docs/scheduling.md, docs/failure-and-retries.md). Times are in seconds.
///
/// Every value is tunable, within a hard safety range checked here. Operators tune them within bounds set at the
/// vault console, in the roster, through a presence-signed `scheduling-tuning` object;
/// ``effective(defaults:bounds:tuning:)`` gives the policy in force.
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

  let tuning: Tuning

  /// The defaults.
  public init() { tuning = Tuning() }

  /// A tuned policy; every value must be within its safety range.
  public init(_ tuning: Tuning) throws(QueuePolicyError) {
    for setting in Self.settings {
      try Self.check(setting.name, tuning[keyPath: setting.value])
    }
    guard tuning.retryBackoff.count <= Self.maximumRetries else {
      throw .outOfRange(setting: "retry_backoff_steps", allowed: 0...Int64(Self.maximumRetries))
    }
    for step in tuning.retryBackoff { try Self.check("retry_backoff", step) }
    guard tuning.nodeLostAfter > tuning.nodeSuspectAfter else { throw .lostNotAfterSuspect }
    self.tuning = tuning
  }

  /// For values already clamped into their safety ranges, with lost after suspect.
  init(clamped tuning: Tuning) { self.tuning = tuning }

  public subscript<Value>(dynamicMember keyPath: KeyPath<Tuning, Value>) -> Value { tuning[keyPath: keyPath] }

  /// A single-valued setting: its name in the safety ranges, its name on the wire (the roster's bounds and the
  /// tuning object), where it is held in each model, and its safety range.
  struct Setting: Sendable {
    let name: String
    let wireName: String
    let value: WritableKeyPath<Tuning, Int64> & Sendable
    let tuned: WritableKeyPath<SchedulingSettings, Int64?> & Sendable
    let bound: WritableKeyPath<SchedulingBounds, TuningBound?> & Sendable
    /// Generous, but never zero: each limit exists to bound something.
    let safetyRange: ClosedRange<Int64>
  }

  /// Every single-valued setting, in the order their refusals are checked.
  static let settings: [Setting] = [
    Setting(
      name: "offer_timeout", wireName: "offer_timeout_seconds", value: \.offerTimeout,
      tuned: \.offerTimeoutSeconds, bound: \.offerTimeoutSeconds, safetyRange: 10...3_600),
    Setting(
      name: "maximum_claim_wait", wireName: "maximum_claim_wait_seconds", value: \.maximumClaimWait,
      tuned: \.maximumClaimWaitSeconds, bound: \.maximumClaimWaitSeconds, safetyRange: 1...120),
    Setting(
      name: "sweep_interval", wireName: "sweep_interval_seconds", value: \.sweepInterval,
      tuned: \.sweepIntervalSeconds, bound: \.sweepIntervalSeconds, safetyRange: 1...60),
    Setting(
      name: "node_suspect_after", wireName: "node_suspect_after_seconds", value: \.nodeSuspectAfter,
      tuned: \.nodeSuspectAfterSeconds, bound: \.nodeSuspectAfterSeconds,
      safetyRange: nodeSuspectAfterSafetyRange),
    Setting(
      name: "node_lost_after", wireName: "node_lost_after_seconds", value: \.nodeLostAfter,
      tuned: \.nodeLostAfterSeconds, bound: \.nodeLostAfterSeconds,
      safetyRange: nodeLostAfterSafetyRange),
    // At least a minute, so a result still in flight is not overtaken by the deadline.
    Setting(
      name: "runtime_grace", wireName: "runtime_grace_seconds", value: \.runtimeGrace,
      tuned: \.runtimeGraceSeconds, bound: \.runtimeGraceSeconds, safetyRange: 60...86_400),
    Setting(
      name: "queued_limit", wireName: "queued_limit", value: \.queuedLimit, tuned: \.queuedLimit,
      bound: \.queuedLimit, safetyRange: 1...10_000),
    Setting(
      name: "live_attempt_limit", wireName: "live_attempt_limit", value: \.liveAttemptLimit,
      tuned: \.liveAttemptLimit, bound: \.liveAttemptLimit, safetyRange: 1...1_000),
    Setting(
      name: "waiting_claims_per_node", wireName: "waiting_claims_per_node", value: \.waitingClaimsPerNode,
      tuned: \.waitingClaimsPerNode, bound: \.waitingClaimsPerNode, safetyRange: 1...16),
    Setting(
      name: "unstarted_offers_per_node", wireName: "unstarted_offers_per_node",
      value: \.unstartedOffersPerNode,
      tuned: \.unstartedOffersPerNode, bound: \.unstartedOffersPerNode, safetyRange: 1...64),
    Setting(
      name: "abandoned_offers_before_exclusion", wireName: "abandoned_offers_before_exclusion",
      value: \.abandonedOffersBeforeExclusion, tuned: \.abandonedOffersBeforeExclusion,
      bound: \.abandonedOffersBeforeExclusion, safetyRange: 1...100),
  ]

  /// The retry back-off, the one setting with a list of values.
  static let retryBackoffWireName = "retry_backoff_seconds"
  static let retryBackoffSafetyRange: ClosedRange<Int64> = 1...86_400
  /// Never suspect before a missed heartbeat, nor lost before three.
  static let nodeSuspectAfterSafetyRange: ClosedRange<Int64> = (2 * heartbeatInterval)...3_600
  static let nodeLostAfterSafetyRange: ClosedRange<Int64> = (4 * heartbeatInterval)...86_400

  /// Hard limits no tuning may leave, by setting name; `retry_backoff` is the range of each step.
  public static let safetyRanges: [String: ClosedRange<Int64>] = Dictionary(
    uniqueKeysWithValues: settings.map { ($0.name, $0.safetyRange) } + [
      ("retry_backoff", retryBackoffSafetyRange)
    ])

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
    .schedulingTuning: 300,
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
