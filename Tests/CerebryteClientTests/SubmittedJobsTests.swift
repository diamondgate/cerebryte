import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The client's record of the job specs it submitted, kept so a result is judged against what it asked for.

@Test(.timeLimit(.minutes(1)))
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

// MARK: Pruning

private let day: Int64 = 86_400

/// Past this second, by the client's clock, a job expiring at `expiresAt` with `maxRuntimeSeconds` can no longer
/// run: no worker begins it later than 480 s past its expiry, and none runs it past its maximum runtime, plus the
/// runtime grace.
private func lastRunnableSecond(expiringAt expiresAt: Int64, maxRuntimeSeconds: Int64) -> Int64 {
  expiresAt + 480 + maxRuntimeSeconds + 300
}

/// A record of a job spec of `fleet`'s, expiring at `expiresAt`.
private func recordedSpec(
  in fleet: Fleet, expiringAt expiresAt: Int64, maxRuntimeSeconds: Int64 = 30
) throws -> SealedJob {
  let signed = try fleet.unsealedJobSpec(expiringAt: expiresAt, maxRuntimeSeconds: maxRuntimeSeconds)
  return SealedJob(
    signed: signed, jobID: try SignedObject(parsing: signed).contentHash.lowercaseHex, recipients: [],
    leftOut: [], refused: [])
}

/// The job could still begin, or still be running, so its record stays, however long ago it was recorded.
@Test(.timeLimit(.minutes(1)))
func aRecordOfAJobThatCouldStillRunIsNeverPruned() throws {
  let scene = try ClientFleet()
  let jobs = SubmittedJobs(database: scene.database)
  let short = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start)
  let long = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start, maxRuntimeSeconds: 3_650 * day)
  try jobs.record(short, at: Fleet.start - 3_650 * day)
  try jobs.record(long, at: Fleet.start - 3_650 * day)

  let last = lastRunnableSecond(expiringAt: Fleet.start, maxRuntimeSeconds: 30)
  #expect(try jobs.prune(at: last, retainingFor: day) == 0)
  #expect(try jobs.spec(of: short.jobID) == short.signed)
  #expect(try jobs.prune(at: last + 1, retainingFor: day) == 1)
  #expect(try jobs.spec(of: short.jobID) == nil)

  #expect(try jobs.prune(at: Fleet.start + 3_650 * day, retainingFor: day) == 0)
  #expect(try jobs.spec(of: long.jobID) == long.signed)
}

/// A job that can no longer run keeps its record until the retention has passed since it was recorded.
@Test(.timeLimit(.minutes(1)))
func aRecordIsPrunedOnlyOnceItsRetentionHasPassed() throws {
  let scene = try ClientFleet()
  let jobs = SubmittedJobs(database: scene.database)
  let job = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start)
  try jobs.record(job, at: Fleet.start)
  #expect(Fleet.start + 90 * day > lastRunnableSecond(expiringAt: Fleet.start, maxRuntimeSeconds: 30))

  #expect(try jobs.prune(at: Fleet.start + 90 * day, retainingFor: 90 * day) == 0)
  #expect(try jobs.spec(of: job.jobID) == job.signed)
  #expect(try jobs.prune(at: Fleet.start + 90 * day + 1, retainingFor: 90 * day) == 1)
  #expect(try jobs.spec(of: job.jobID) == nil)
}

/// Times past the end of the integers mean never, whether the job's last running second or the retention's start.
@Test(.timeLimit(.minutes(1)))
func aRecordWhoseTimesOverflowIsNeverPruned() throws {
  let scene = try ClientFleet()
  let jobs = SubmittedJobs(database: scene.database)
  let late = try recordedSpec(in: scene.fleet, expiringAt: Int64.max - 100)
  let longest = try recordedSpec(
    in: scene.fleet, expiringAt: Int64.max - (1 << 53), maxRuntimeSeconds: (1 << 53) - 1)
  try jobs.record(late, at: 0)
  try jobs.record(longest, at: 0)
  #expect(try jobs.prune(at: Int64.max, retainingFor: day) == 0)
  #expect(try jobs.spec(of: late.jobID) == late.signed)
  #expect(try jobs.spec(of: longest.jobID) == longest.signed)

  let old = try recordedSpec(in: scene.fleet, expiringAt: Int64.min + 4_000)
  try jobs.record(old, at: Int64.min)
  #expect(try jobs.prune(at: Int64.min + 5_000, retainingFor: day) == 0)
  #expect(try jobs.spec(of: old.jobID) == old.signed)
}

/// A record whose spec does not parse cannot show that its job can no longer run, so it stays.
@Test(.timeLimit(.minutes(1)))
func anUnreadableRecordIsNeverPruned() throws {
  let scene = try ClientFleet()
  let jobID = String(repeating: "ab", count: 32)
  try scene.database.withConnection {
    try $0.run(
      "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at) VALUES (?1, x'01', 0)", .text(jobID))
  }
  let jobs = SubmittedJobs(database: scene.database)
  #expect(try jobs.prune(at: Fleet.start + 3_650 * day, retainingFor: day) == 0)
  #expect(try jobs.spec(of: jobID) == Data([1]))
}

/// One prune looks at the oldest records only, at most ``SubmittedJobs/pruneBatch`` of them, so a submit is never
/// held up by a long backlog.
@Test(.timeLimit(.minutes(1)))
func pruningTakesABoundedBatchOfTheOldestRecords() throws {
  let scene = try ClientFleet()
  let spec = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start).signed
  let count = SubmittedJobs.pruneBatch + 1
  try scene.database.withConnection { connection in
    for index in 0..<count {
      try connection.run(
        "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at) VALUES (?1, ?2, ?3)",
        .text(String(format: "%064x", count - index)), .blob(spec), .integer(Fleet.start + Int64(index)))
    }
  }
  let jobs = SubmittedJobs(database: scene.database)
  let now = Fleet.start + 90 * day
  #expect(try jobs.prune(at: now, retainingFor: day) == SubmittedJobs.pruneBatch)
  let left = try scene.database.withConnection { connection in
    try connection.rows("SELECT job_id FROM submitted_jobs", []) { try $0.text(0) }
  }
  #expect(left == [String(format: "%064x", 1)])
  #expect(try jobs.prune(at: now, retainingFor: day) == 1)
}

/// A pruned job reads as one this client never recorded: its result is not called verified.
@Test(.timeLimit(.minutes(1)))
func theResultOfAPrunedJobIsUnverifiedForWantOfItsSpec() throws {
  let scene = try ClientFleet()
  let held = HeldRoster(head: scene.roster, checkpoint: nil)
  let job = try JobRequests(
    identity: SessionIdentity(id: ClientFleet.client, key: scene.clientKey), clock: scene.clock
  ).job(
    Schedule(
      jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: 1 << 30),
      retrySafety: .idempotent, maxRuntimeSeconds: 30),
    payload: JobPayload(task: .diagnostic(DiagnosticTask(runSeconds: 1, exitCode: 0))),
    prekeys: [try scene.fleet.publishedPrekey(for: Fleet.mac)], under: held)
  let jobs = SubmittedJobs(database: scene.database)
  try jobs.record(job, at: Fleet.start)
  let result = try scene.fleet.result(job.jobID, attempt: 1, outcome: .succeeded, by: Fleet.mac, exitCode: 0)
  func verdict() throws -> ResultVerdict {
    ResultCheck.verdict(
      on: result, of: job.jobID, spec: try jobs.spec(of: job.jobID), submitter: ClientFleet.client,
      attempts: [(1, Fleet.mac)], under: held)
  }
  guard case .verified = try verdict() else {
    Issue.record("the result of a recorded job verifies")
    return
  }
  #expect(try jobs.prune(at: Fleet.start + 90 * day + 1, retainingFor: 90 * day) == 1)
  #expect(try verdict() == .unverified("job_spec_not_held"))
}
