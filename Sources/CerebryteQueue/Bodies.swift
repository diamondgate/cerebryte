import CerebryteProtocol
import Foundation

/// `scheduling-tuning` (docs/spec/job-spec.md): the whole tuning, replacing the current one. A setting it leaves
/// out takes its default.
public struct SchedulingTuningBody: Codable, Equatable, Sendable {
  /// Content hash of the tuning this one replaces; absent for the first.
  public var previousHash: Data?
  public var settings: SchedulingSettings

  public init(previousHash: Data?, settings: SchedulingSettings) {
    self.previousHash = previousHash
    self.settings = settings
  }

  enum CodingKeys: String, CodingKey {
    case previousHash = "previous_hash"
    case settings
  }
}

/// The queue's tunable settings by their names on the wire, as in the roster's scheduling bounds. Times are in
/// seconds.
public struct SchedulingSettings: Codable, Equatable, Sendable {
  public var offerTimeoutSeconds: Int64?
  public var maximumClaimWaitSeconds: Int64?
  public var sweepIntervalSeconds: Int64?
  public var nodeSuspectAfterSeconds: Int64?
  public var nodeLostAfterSeconds: Int64?
  public var runtimeGraceSeconds: Int64?
  public var queuedLimit: Int64?
  public var liveAttemptLimit: Int64?
  public var waitingClaimsPerNode: Int64?
  public var unstartedOffersPerNode: Int64?
  public var abandonedOffersBeforeExclusion: Int64?
  /// The wait before each infrastructure retry; its count is the retry limit.
  public var retryBackoffSeconds: [Int64]?

  public init() {}

  enum CodingKeys: String, CodingKey {
    case offerTimeoutSeconds = "offer_timeout_seconds"
    case maximumClaimWaitSeconds = "maximum_claim_wait_seconds"
    case sweepIntervalSeconds = "sweep_interval_seconds"
    case nodeSuspectAfterSeconds = "node_suspect_after_seconds"
    case nodeLostAfterSeconds = "node_lost_after_seconds"
    case runtimeGraceSeconds = "runtime_grace_seconds"
    case queuedLimit = "queued_limit"
    case liveAttemptLimit = "live_attempt_limit"
    case waitingClaimsPerNode = "waiting_claims_per_node"
    case unstartedOffersPerNode = "unstarted_offers_per_node"
    case abandonedOffersBeforeExclusion = "abandoned_offers_before_exclusion"
    case retryBackoffSeconds = "retry_backoff_seconds"
  }
}

extension SchedulingTuningBody {
  func validated() throws(QueueRejection) {
    if let previousHash, previousHash.count != 32 {
      throw .invalidBody("previous_hash must be a 32-byte content hash")
    }
  }
}
