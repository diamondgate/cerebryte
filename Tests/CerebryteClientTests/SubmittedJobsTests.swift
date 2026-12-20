import CerebryteJobs
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The client's record of the job specs it submitted, kept so a result is judged against what it asked for.

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aSubmittedJobsSpecIsKeptByItsJobID() throws {
  let scene = try ClientFleet()
  let job = try JobRequests(
    identity: SessionIdentity(id: ClientFleet.client, key: scene.clientKey), clock: scene.clock
  ).job(
    Schedule(
      jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: 1 << 30),
      retrySafety: .idempotent, maxRuntimeSeconds: 30),
    payload: JobPayload(task: .diagnostic(DiagnosticTask(runSeconds: 1, exitCode: 0))),
    prekeys: [try scene.fleet.publishedPrekey(for: Fleet.mac)],
    under: HeldRoster(head: scene.roster, checkpoint: nil))
  let jobs = SubmittedJobs(database: scene.database)
  #expect(try jobs.spec(of: job.jobID) == nil)
  try jobs.record(job, at: Fleet.start)
  // Recorded again before a second try at submitting: the same bytes under the same id.
  try jobs.record(job, at: Fleet.start + 1)
  #expect(try jobs.spec(of: job.jobID) == job.signed)
  #expect(try jobs.spec(of: String(repeating: "0", count: 64)) == nil)
}
