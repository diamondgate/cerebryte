import Foundation

/// Something the operator is to be alerted to, raised by the worker once per occurrence; logged as a warning
/// until the alert webhook exists.
public enum WorkerAlert: Equatable, Sendable {
  /// A roster with valid signatures was refused. `claimedVersion` is what its body says, unverified.
  case rosterRefused(reason: String, claimedVersion: UInt64?, source: WorkerRosterSource)
  /// A checkpoint was refused: one with valid signatures delivered, or the stored one dropped at start.
  case rosterCheckpointRefused(reason: String, source: WorkerRosterSource)
  /// Two rosters with valid signatures share a version. Hashes are lowercase hex; `published` is `none` for a
  /// roster that names no roster before it.
  case rosterForkDetected(version: UInt64, held: String, published: String)
  /// No checkpoint names the worker's roster within `boundSeconds`; `ageSeconds` is nil when none names it at
  /// all. Raised once per crossing.
  case rosterStale(ageSeconds: Int64?, boundSeconds: Int64)
  /// The roster lists this node under another key than the one pinned at init: the worker claims nothing under
  /// it.
  case identityKeyMismatch(rosterVersion: UInt64)
  /// A cancel relayed for a running attempt failed verification, so the attempt runs on. Raised once per cancel
  /// and attempt.
  case cancelRefused(jobID: String, attempt: Int64, reason: String)
  /// The coordinator refused a result as `stale_attempt` or `outcome_not_allowed`: it has moved on, having either
  /// recorded an earlier copy whose answer was lost or ended the attempt. The worker cannot tell which, and stops
  /// sending it.
  case resultDeliveryUnconfirmed(jobID: String, attempt: Int64, reason: String)
  /// No heartbeat has been accepted for longer than the configured threshold, by default the coordinator's
  /// suspect threshold: by now the coordinator treats the node as suspect. Refused heartbeats do not count, since
  /// the coordinator does not count them either, unless the worker's roster takes the node out of service, when
  /// refusals are expected and nothing is raised. Raised once per outage; the next accepted heartbeat logs
  /// `coordinator_reachable`. `unansweredSeconds` is the time since the last accepted heartbeat.
  case coordinatorUnreachable(unansweredSeconds: Int64)
  /// `count` attempts on this node were fenced within `windowSeconds`: more than the coordinator reclaiming
  /// work now and then, such as a node that keeps losing its link or a coordinator that keeps reassigning its
  /// work. Raised once per window.
  case attemptsFencedRepeatedly(count: Int, windowSeconds: Int64)
  /// The coordinator refused a heartbeat or result as `expired` or `not_yet_valid` (`reason`): the worker's clock
  /// or the coordinator's is out of step. Raised once per episode, which an answered heartbeat or an accepted
  /// result ends.
  case clockSkewSuspected(reason: String)
  /// The system clock went more than `clock_backwards_limit_seconds` behind the mark: the worker takes no new work
  /// until it is back (docs/spec/time.md, "States"). Raised once per episode, which ends once the clock is `ok`.
  case clockBehind(behindSeconds: Int64, highWater: Int64)
  /// The system clock stepped forward, or creeping steps added up to a step: the new time is adopted once it has
  /// held for `settleSeconds`, and the worker takes no new work meanwhile. Raised every time.
  case clockSteppedForward(stepSeconds: Int64, settleSeconds: Int64)
  /// A signed clock reset replaced the mark `replacedHighWater` with `highWater`, the system clock when applied
  /// (docs/spec/time.md, "Reset"). `resetHash` is the reset's content hash, lowercase hex. Raised every time.
  case clockResetApplied(replacedHighWater: Int64, highWater: Int64, resetHash: String)
  /// The coordinator reports this node's clock past its warn limit, or too uncertain to show within it
  /// (docs/spec/time.md, "Limits"). Its word only: the worker refuses nothing on it. Raised at each move into
  /// `warning`.
  case clockOffsetWarning(ReportedClockStanding)
  /// As ``clockOffsetWarning(_:)``, past the coordinator's refuse limit: the coordinator offers the node no new
  /// work until it is back within it. Raised at each move into `refused`.
  case clockOffsetRefused(ReportedClockStanding)
  /// The coordinator has held no valid prekey of this node for `unpublishedSeconds`, at least 15 minutes: no new
  /// job can be sealed to the node. Raised once per episode, unless the roster takes the node out of service.
  case prekeyUnpublished(unpublishedSeconds: Int64)
  /// An offered job's sealed payload names this node, and the node holds the prekey it names, but it does not open
  /// under the spec's binding: corruption or tampering, since an honest submitter never seals such a box. Raised
  /// every time.
  case payloadUnsealFailed(jobID: String, attempt: Int64)
  /// The coordinator keeps naming prekeys of this node that the worker does not hold, faster than the worker
  /// replaces its prekey for them (`rate_limited`) or once it holds as many as it may (`too_many_prekeys`). Raised
  /// at most once per 15 minutes.
  case prekeyChurn(coordinatorPrekeyID: UUID, reason: String)
  /// The answer to this device's enrollment request failed its signature, request, trust or chain checks
  /// (docs/spec/enrollment.md, "Adoption"): nothing was written, and the enrollment ended. Suspect the coordinator,
  /// or a key that is not the bundle's. Raised every time.
  case enrollmentResponseRefused(requestID: UUID, reason: String)
}

/// Where the worker took a roster or checkpoint from.
public enum WorkerRosterSource: String, Equatable, Sendable {
  /// Its own store: at start, or when a delivery repeats a roster stored past the one held.
  case load
  /// A heartbeat reply, or a heartbeat refused after its signatures verified.
  case heartbeat
  /// The signed directory, read to catch up before a session with the coordinator opens.
  case directory
}
