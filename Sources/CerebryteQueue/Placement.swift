import CerebryteJobs
import CerebryteProtocol
import Foundation

/// What the roster lets a node be offered, whatever it reports: the one rule placement and
/// `job_without_recipient` share, so a job is raised as without a recipient exactly when placement could never
/// offer it to any of them.
struct NodeEligibility {
  let node: String
  /// From the roster, never from the node's own claim.
  let labels: Set<String>
  /// The node's roster caps, as a capacity.
  let ceiling: Capacity
  private let grants: GrantEvaluator
  private let now: Int64

  /// Nil unless `node` is an active node of `roster` at `now`, with capacity caps.
  init?(_ node: String, under roster: VerifiedRoster, at now: Int64) {
    guard JobQueue.isActive(node, in: roster, at: now),
      let identity = roster.document.identities.first(where: { $0.id == node }), identity.kind == .node,
      let caps = identity.capacityCaps, let ceiling = Capacity.ceiling(of: caps)
    else { return nil }
    self.node = node
    self.labels = Set(identity.labels)
    self.ceiling = ceiling
    self.grants = GrantEvaluator(roster: roster)
    self.now = now
  }

  /// Whether the roster lets the node run `job`: its labels include the job's, its caps hold the job, and its
  /// `node.jobs.run` covers it.
  func allows(_ job: JobRow) -> Bool {
    Set(job.schedule.nodeLabels).isSubset(of: labels) && job.schedule.resources.fit(in: ceiling.resources)
      && grants.evaluate(
        .nodeJobsRun, by: node, attributes: JobQueue.runAttributes(of: job, labels: labels), evidence: .none,
        at: now) == .allowed
  }
}

/// What placement knows about the claiming node.
struct PlacementNode: Equatable {
  /// From the roster, never from the node's own claim.
  let labels: Set<String>
  /// Allocatable capacity from its last heartbeat, less what its live attempts hold.
  let free: Resources
  /// Jobs never to be offered to this node again: refused by it, or let lapse too often.
  let excluded: Set<Data>
  /// Jobs whose payload is sealed to this node: the only ones it can open.
  let sealedTo: Set<Data>
}

/// What placement knows about submitters.
struct PlacementLimits: Equatable {
  /// Live attempts per submitter.
  let liveAttempts: [String: Int]
  /// Submitters held to ``QueuePolicy/liveAttemptLimit``.
  let limited: Set<String>
  let liveAttemptLimit: Int
}

/// The job to offer a node, or nil: a pure function of its inputs (docs/spec/job-queue.md, "Placement").
/// Candidates are dispatchable queued jobs; the order is band, then submission time, then job id, integers
/// only and nothing random. CPU is not checked in M0.
func place(_ candidates: [JobRow], on node: PlacementNode, limits: PlacementLimits) -> JobRow? {
  candidates
    .filter { job in
      node.sealedTo.contains(job.id) && !node.excluded.contains(job.id)
        && Set(job.schedule.nodeLabels).isSubset(of: node.labels)
        && job.schedule.resources.fit(in: node.free)
        && (!limits.limited.contains(job.submitter)
          || limits.liveAttempts[job.submitter, default: 0] < limits.liveAttemptLimit)
    }
    .min { first, second in
      if first.schedule.band != second.schedule.band { return first.schedule.band < second.schedule.band }
      if first.submittedAt != second.submittedAt { return first.submittedAt < second.submittedAt }
      return first.id.lexicographicallyPrecedes(second.id)
    }
}
