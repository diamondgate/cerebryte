import Foundation
import Synchronization
import Testing

@testable import cerebryte

// A coordinator taken over answers inside the session as it likes. Nothing it answers about one job may be shown as
// another's, and a result is judged only for the job the client asked about.

/// Job `served`, submitted and run by `mac-1`, with its genuine result; and job `asked`, submitted and still queued.
private func twoJobs(_ scene: CommandScene) async throws -> (served: String, asked: String) {
  let jobs = Mutex<(served: String, asked: String)>(("", ""))
  try await serving(scene) { coordinator in
    let served = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    try await scene.work()
    let asked = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    jobs.withLock { $0 = (served, asked) }
  }
  return jobs.withLock { $0 }
}

@Test(.timeLimit(.minutes(1)))
func aReadAnsweredWithAnotherJobIsRefused() async throws {
  let scene = try await CommandScene()
  let (served, asked) = try await twoJobs(scene)
  try await serving(scene, making: .reads(serving: served)) { coordinator in
    for arguments in [["status", asked], ["status", asked, "--json"]] {
      let ran = await scene.run(arguments, at: coordinator)
      #expect(ran.status == 5, "\(arguments)")
      #expect(ran.output.isEmpty, "\(arguments)")
      #expect(ran.error.contains("invalid_response"), "\(arguments)")
      #expect(!ran.error.contains("verified"), "\(arguments)")
    }
    let waited = await scene.run(["submit", "--wait"], at: coordinator)
    #expect(waited.status == 5)
    #expect(!waited.output.contains("verified"))
    #expect(waited.error.contains("invalid_response"))
  }
}

@Test(.timeLimit(.minutes(1)))
func anotherJobsResultRelabeledAsTheJobAskedForIsUnverified() async throws {
  let scene = try await CommandScene()
  let (served, asked) = try await twoJobs(scene)
  try await serving(scene, making: .relabeledReads(serving: served)) { coordinator in
    let text = await scene.run(["status", asked], at: coordinator)
    #expect(text.status == 0, "\(text.output) \(text.error)")
    #expect(text.output.contains("job_id: \(asked)"))
    #expect(text.output.contains("result: unverified (result_job_mismatch)"))
    #expect(!text.output.contains("result: verified"))

    let json = await scene.run(["status", asked, "--json"], at: coordinator)
    #expect(json.status == 0)
    #expect(json.error.contains("unverified (result_job_mismatch)"))
    #expect(!json.error.contains("result: verified"))

    let waited = await scene.run(["submit", "--wait"], at: coordinator)
    #expect(waited.status == 0)
    #expect(waited.output.contains("result: unverified (result_job_mismatch)"))
    #expect(!waited.output.contains("result: verified"))
  }
}

@Test(.timeLimit(.minutes(1)))
func aSubmissionOrCancelAnsweredForAnotherJobIsNotTakenAsDone() async throws {
  let scene = try await CommandScene()
  let (served, asked) = try await twoJobs(scene)
  try await serving(scene, making: .answers(naming: served)) { coordinator in
    let submitted = await scene.run(["submit"], at: coordinator)
    #expect(submitted.status == 5)
    #expect(!submitted.output.contains(served))
    #expect(submitted.error.contains("invalid_response"))

    let cancelled = await scene.run(["cancel", asked], at: coordinator)
    #expect(cancelled.status == 5)
    #expect(cancelled.output.isEmpty)
    #expect(cancelled.error.contains("invalid_response"))
  }
}
