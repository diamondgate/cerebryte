import CerebryteJobs
import Foundation

/// What placement knows about the claiming node.
struct PlacementNode: Equatable {
  /// From the roster, never from the node's own claim.
  let labels: Set<String>
  /// Allocatable capacity from its last heartbeat, less what its live attempts hold.
  let free: Resources
  /// Jobs never to be offered to this node again: refused by it, or let lapse too often.
  let excluded: Set<Data>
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
      let resources = job.schedule.resources
      return !node.excluded.contains(job.id)
        && Set(job.schedule.nodeLabels).isSubset(of: node.labels)
        && resources.memoryBytes <= node.free.memoryBytes
        && resources.gpus <= node.free.gpus
        && resources.macosVMSlots <= node.free.macosVMSlots
        && (!limits.limited.contains(job.submitter)
          || limits.liveAttempts[job.submitter, default: 0] < limits.liveAttemptLimit)
    }
    .min { first, second in
      if first.schedule.band != second.schedule.band { return first.schedule.band < second.schedule.band }
      if first.submittedAt != second.submittedAt { return first.submittedAt < second.submittedAt }
      return first.id.lexicographicallyPrecedes(second.id)
    }
}
