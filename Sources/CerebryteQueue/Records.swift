import CerebryteCore
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// A job as the queue reports it. Advisory: verifiers trust signed objects, not this.
public struct JobRecord: Equatable, Sendable {
  /// Lowercase hex SHA-256 content hash of the job-spec object.
  public let jobID: String
  public let state: JobState
  public let stateReason: TransitionReason
  /// Roster id of the job spec's signer.
  public let submitter: String
  public let jobClass: String
  public let band: Band
  public let nodeLabels: [String]
  public let resources: Resources
  public let retrySafety: RetrySafety
  public let maxRuntimeSeconds: Int64
  public let issuedAt: Int64
  public let expiresAt: Int64
  public let submittedAt: Int64
  public let notBefore: Int64
  public let infrastructureRetries: Int64
  public let attempts: [AttemptRecord]
  public let history: [JobHistoryEntry]
  /// The worker-signed `attempt-result` of the latest attempt that has one, exact bytes.
  public let resultObject: Data?
}

public struct AttemptRecord: Equatable, Sendable {
  public let number: Int64
  public let nodeID: String
  public let state: AttemptState
  public let offeredAt: Int64
  public let offerExpiresAt: Int64
  public let startedAt: Int64?
  public let endedAt: Int64?
  public let endReason: TransitionReason?
  /// While running, when the sweep is expected to have settled it under the policy in force at this read.
  public let settlesBy: Int64?
}

/// One entry of a job's append-only decision log.
public struct JobHistoryEntry: Equatable, Sendable {
  public let sequence: Int64
  public let at: Int64
  public let fromState: JobState?
  public let toState: JobState
  public let attempt: Int64?
  public let nodeID: String?
  public let reason: TransitionReason
}

public enum SubmitOutcome: Equatable, Sendable {
  case created(JobRecord)
  /// The same job spec was already queued; resubmitting it changes nothing.
  case existing(JobRecord)
}

/// An attempt offered to the claiming node. The worker verifies `jobSpec` and acknowledges with
/// `startAttempt` before running anything.
public struct Offer: Equatable, Sendable {
  public let jobID: String
  public let attempt: Int64
  /// The signed job spec, exact bytes.
  public let jobSpec: Data
  public let offerExpiresAt: Int64
}

public enum ClaimOutcome: Equatable, Sendable {
  case offer(Offer)
  /// Nothing fit within the wait.
  case noWork
}

public enum StopReason: String, Sendable, CaseIterable {
  /// A newer attempt of the job exists, or the job is terminal.
  case superseded
  case notAssignedToNode = "not_assigned_to_node"
  case unknownAttempt = "unknown_attempt"
  /// The submitter canceled the job; the signed cancel is attached for the worker to verify.
  case canceled
  /// The job's spec expired while its offer was held; the worker checks the spec's own expiry.
  case jobExpired = "job_expired"
}

/// What a node may do with an attempt its heartbeat listed. A worker runs an attempt only once told `started`,
/// by `startAttempt` or here.
public enum AttemptStatus: Equatable, Sendable {
  /// Run it: started by this heartbeat, or already running.
  case started
  /// Never started, and no longer offered: the offer lapsed, was superseded or was canceled. Do not run it.
  case withdrawn
  /// Stop it. For `canceled`, the submitter's signed cancel, for the worker to verify.
  case stop(StopReason, cancelObject: Data?)
}

/// The coordinator's answer about one attempt a heartbeat listed.
public struct AttemptReply: Equatable, Sendable {
  public let jobID: String
  public let attempt: Int64
  public let status: AttemptStatus
}

public struct JobPage: Equatable, Sendable {
  public let jobs: [JobRecord]
  /// Opaque; present when more jobs follow.
  public let nextCursor: String?
}

/// Something the operator is to be alerted to. Raised once per occurrence, after the change is stored;
/// metrics and alerting consume them (docs/spec/job-queue.md, "Offers that lapse").
public enum QueueAlert: Equatable, Sendable {
  /// The node reported a result for an attempt it was never told `started`, against the worker contract.
  case startedWithoutAcknowledgment(node: String, jobID: String, attempt: Int64)
  /// A new roster or a new engine default moved a setting in force; `reason` names which. Values are as on the
  /// wire, in JSON.
  case schedulingSettingChanged(
    reason: SettingMoveReason, setting: String, from: String, to: String, rosterVersion: UInt64)
  /// The roster bounds one node liveness threshold so that no valid pair exists: both are at the engine
  /// defaults.
  case livenessThresholdsAtEngineDefaults(rosterVersion: UInt64)
  /// A roster checkpoint was refused; a node holding no checkpoint is stale.
  case rosterCheckpointRefused(reason: String, source: RosterSource)
  /// A relay admission record was refused: published, once its signature verified and unless it could be a copy of a
  /// genuine one, or held and dropped at start.
  case relayAdmissionRefused(reason: String, source: RosterSource)
  /// The current roster names a relay, and the coordinator holds no unexpired record of whom it admits for it:
  /// `heldExpiresAt` is the held record's expiry, nil with none held. Raised once per crossing.
  case relayAdmissionStale(rosterVersion: UInt64, heldExpiresAt: Int64?)
  /// A published roster was refused. `claimedVersion` is what its body says, unverified.
  case rosterRefused(reason: String, source: RosterSource, claimedVersion: UInt64?)
  /// A roster with valid signatures names a different roster at a version the coordinator holds: two rosters
  /// share a version. Hashes are lowercase hex.
  case rosterForkDetected(version: UInt64, held: String, published: String)
  /// The coordinator's roster went past a staleness bound (docs/permissions.md, "Roster staleness"): no
  /// checkpoint naming it within `boundSeconds`. `ageSeconds` is nil when none names it at all. Raised once
  /// per crossing.
  case rosterStale(ageSeconds: Int64?, boundSeconds: Int64)
  /// An alive node that may run jobs has held no valid prekey for `missingSeconds`, at least two heartbeat
  /// intervals: no job can be sealed to it. Raised once until it holds one again.
  case nodeWithoutPrekey(node: String, missingSeconds: Int64)
  /// A queued job none of whose recipients could be offered it under the current roster: each is inactive, not in
  /// the roster, without the grant or the labels, too small, or excluded from the job. It waits, since a roster can
  /// change, until its spec expires. Raised once per job; `jobID` is lowercase hex.
  case jobWithoutRecipient(jobID: String)
  /// A sealing check failed, after the work it follows, which went on. Tried again at the next sweep, and raised
  /// once until it next succeeds; `reason` is the queue's.
  case sealingCheckFailed(check: SealingCheck, reason: String)
  /// An enrollment request named a token id no slot is open for: never announced, or expired. Someone holds an
  /// expired or unannounced bundle, or is guessing. Raised at most once per window, for the token id of the request
  /// that raised it, lowercase; `suppressed` counts those not raised since the last.
  case enrollmentWithoutToken(tokenID: String, suppressed: Int)
  /// The node refused `refusals` offers of the job because its clock refuses new work, as an honest worker would
  /// only across that many episodes of its clock refusing: it is excluded from the job. Raised once per node and
  /// job; `jobID` is lowercase hex.
  case clockRefusalsRepeated(node: String, jobID: String, refusals: Int64)
  /// The node's clock standing moved to `warning`: by the coordinator's reading, its clock is beyond the warn limit,
  /// or cannot be told within it (docs/spec/time.md, "Limits"). Raised once per move.
  case clockOffsetWarning(node: String, figures: ClockOffsetFigures)
  /// The node's clock standing moved to `refused`, as for `warning` against the refuse limit: it gets no new work.
  /// Raised once per move.
  case clockOffsetRefused(node: String, figures: ClockOffsetFigures)
  /// More than `clock_offset_refused_share_percent` of the alive nodes measured since the coordinator started, and at
  /// least `clock_offset_refused_share_min_nodes` of them, stand `refused` at once: the coordinator's own clock is the
  /// likelier one wrong. `medianOffsetMilliseconds` is the median of their latest readings, nil with none. Raised
  /// once per crossing; nothing of it changes how a node is judged (docs/spec/time.md, "Limits").
  case clockOffsetRefusedShare(refused: Int64, measured: Int64, medianOffsetMilliseconds: Int64?)
  /// Some alive node, `nodes` of them as it is raised, has been heard `unmeasured` for longer than
  /// `clock_offset_unmeasured_after_seconds`. Raised once, until none does.
  case clockUnmeasuredNodes(nodes: Int64)
  /// The node would be lost but for its refused heartbeats counted toward its liveness: `silentSeconds` have passed
  /// since its last heartbeat taken, more than `lostAfterSeconds`. Meanwhile it hears no stop or cancel, since only a
  /// heartbeat taken is answered (docs/spec/job-queue.md, "Node liveness"). Raised once, until a heartbeat is taken
  /// from it or it is lost.
  case nodeLivenessCredited(node: String, silentSeconds: Int64, lostAfterSeconds: Int64)
}

/// Why a node stopped being alive on credits alone, after `node_liveness_credited` was raised for it.
public enum CreditedLivenessEnd: String, Sendable {
  case heartbeatTaken = "heartbeat_taken"
  case nodeLost = "node_lost"
}

/// The coordinator's current roster and how current it is.
public struct RosterState: Equatable, Sendable {
  public let version: UInt64
  public let contentHash: Data
  public let epoch: UInt64
  public let development: Bool
  /// The newest checkpoint naming this roster; nil when none does.
  public let checkpointIssuedAt: Int64?
}

/// What publishing a roster did.
public struct RosterPublication: Sendable {
  public let state: RosterState
  /// The roster adopted now; nil when the same bytes were already held.
  public let adopted: VerifiedRoster?
}

/// The labels of `roster_rejections_total` and `roster_checkpoint_rejections_total` (docs/operations.md):
/// which kind of object was refused, where it came from and why.
public struct RosterRejectionLabels: Hashable, Sendable {
  /// ``ObjectType/roster`` or ``ObjectType/rosterCheckpoint``.
  public let objectType: ObjectType
  public let source: RosterSource
  public let reason: String

  public init(objectType: ObjectType, source: RosterSource, reason: String) {
    self.objectType = objectType
    self.source = source
    self.reason = reason
  }
}

/// The labels of `authz_decisions_total` for the coordinator's reads (docs/operations.md): the permission, `allowed`
/// or `denied`, and the denial's reason, empty when allowed.
public struct ReadDecisionLabels: Hashable, Sendable {
  public let permission: String
  public let result: String
  public let reason: String

  public init(permission: String, result: String, reason: String) {
    self.permission = permission
    self.result = result
    self.reason = reason
  }

  init(_ permission: Permission, _ decision: AuthorizationDecision) {
    switch decision {
    case .allowed: self.init(permission: permission.name, result: "allowed", reason: "")
    case .denied(let denial):
      self.init(permission: permission.name, result: "denied", reason: denial.rawValue)
    }
  }
}

/// Where a roster or checkpoint came from.
public enum RosterSource: String, Equatable, Sendable {
  /// The coordinator's own store, at start.
  case load
  /// A `PUT` to the coordinator.
  case publish
}

/// Why the policy in force changed (docs/spec/job-queue.md, "Tunable values").
public enum PolicyEventReason: String, Equatable, Sendable {
  /// The first policy computed on this database, with nothing before it to compare.
  case baseline
  /// A new roster changed the bounds without moving any value; recorded so the next recompute compares with
  /// the bounds in force.
  case boundsRecorded = "bounds_recorded"
  case tuningApplied = "tuning_applied"
  case boundsClamped = "bounds_clamped"
  case boundsWidened = "bounds_widened"
  case tuningPinnedByRoster = "tuning_pinned_by_roster"
  case engineDefaultChanged = "engine_default_changed"

  init(_ reason: SettingMoveReason) {
    switch reason {
    case .boundsClamped: self = .boundsClamped
    case .boundsWidened: self = .boundsWidened
    case .tuningPinnedByRoster: self = .tuningPinnedByRoster
    case .engineDefaultChanged: self = .engineDefaultChanged
    }
  }
}

/// What moved one setting in force when the coordinator recomputed the policy.
public enum SettingMoveReason: String, Equatable, Sendable {
  /// A new roster's bounds pulled the setting away from its tuned value or default.
  case boundsClamped = "bounds_clamped"
  /// A new roster's bounds let the setting move back toward its tuned value or default.
  case boundsWidened = "bounds_widened"
  /// A new roster no longer bounds the setting, so it is at its default.
  case tuningPinnedByRoster = "tuning_pinned_by_roster"
  /// The engine's default for the setting changed; the bounds did not move it.
  case engineDefaultChanged = "engine_default_changed"
}

/// A `scheduling-tuning` the coordinator applied.
public struct AppliedTuning: Equatable, Sendable {
  /// The next tuning's `previous_hash`.
  public let contentHash: Data
  public let signer: String
  public let appliedAt: Int64
  /// The exact signed bytes.
  public let object: Data
}

/// The queue's scheduling policy: the roster's bounds, the current tuning and the values in force.
public struct SchedulingState: Equatable, Sendable {
  public let rosterVersion: UInt64
  public let bounds: SchedulingBounds?
  public let tuning: AppliedTuning?
  public let effective: QueuePolicy
}

/// The answer to a heartbeat.
public struct HeartbeatReply: Equatable, Sendable {
  /// The node the heartbeat was signed by, and the clock it reported, which the answer's times measure.
  public let node: String
  public let clock: HeartbeatClock
  /// The limits this heartbeat judges the node's clock offset by, under the roster it was taken under.
  package let clockLimits: ClockOffsetLimits
  /// One per attempt the heartbeat listed, in its order.
  public let attempts: [AttemptReply]
  /// The longest `wait_seconds` a claim may ask for now; it can change with the tuning.
  public let maximumClaimWait: Int64
  public let roster: RosterDelivery
  /// The prekey the coordinator holds for the node, when it holds a valid one: a node that holds another
  /// publishes its own again.
  public let prekeyID: UUID?
  /// A `clock-reset` held for the node that replaces the mark its heartbeat reports, exact bytes.
  public let clockReset: Data?
}

/// What a heartbeat reply carries for the node's roster (docs/spec/job-queue.md, "Heartbeat").
public struct RosterDelivery: Equatable, Sendable {
  /// Exact signed rosters newer than the heartbeat header's roster version, oldest first.
  public let rosters: [Data]
  /// The coordinator's current roster version.
  public let rosterVersion: UInt64
  /// The newest checkpoint naming the current roster, exact bytes.
  public let checkpoint: Data?
}

extension QueueAlert {
  static func rosterForkDetected(_ fork: RosterFork) -> QueueAlert {
    .rosterForkDetected(
      version: fork.version, held: fork.held.lowercaseHex, published: fork.published?.lowercaseHex ?? "none")
  }
}
