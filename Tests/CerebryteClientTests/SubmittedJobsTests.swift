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
  let endless = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start, maxRuntimeSeconds: Int64.max - 100)
  try jobs.record(late, at: 0)
  try jobs.record(longest, at: 0)
  try jobs.record(endless, at: 0)
  #expect(try runnableUntil(of: endless.jobID, in: scene.database) == .some(nil))
  #expect(try runnableUntil(of: late.jobID, in: scene.database) == .some(nil))
  #expect(try runnableUntil(of: longest.jobID, in: scene.database) == .some(nil))
  #expect(try jobs.prune(at: Int64.max, retainingFor: day) == 0)
  #expect(try jobs.spec(of: late.jobID) == late.signed)
  #expect(try jobs.spec(of: longest.jobID) == longest.signed)
  #expect(try jobs.spec(of: endless.jobID) == endless.signed)

  let old = try recordedSpec(in: scene.fleet, expiringAt: Int64.min + 4_000)
  try jobs.record(old, at: Int64.min)
  #expect(try jobs.prune(at: Int64.min + 5_000, retainingFor: day) == 0)
  #expect(try jobs.spec(of: old.jobID) == old.signed)
}

/// A record whose spec does not parse cannot show that its job can no longer run: it is recorded with no last
/// running second, and stays.
@Test(.timeLimit(.minutes(1)))
func anUnreadableRecordIsNeverPruned() throws {
  let scene = try ClientFleet()
  let jobID = String(repeating: "ab", count: 32)
  let jobs = SubmittedJobs(database: scene.database)
  try jobs.record(
    SealedJob(signed: Data([1]), jobID: jobID, recipients: [], leftOut: [], refused: []), at: 0)
  #expect(try runnableUntil(of: jobID, in: scene.database) == .some(nil))
  #expect(try jobs.prune(at: Fleet.start + 3_650 * day, retainingFor: day) == 0)
  #expect(try jobs.spec(of: jobID) == Data([1]))
}

/// A record with no last running second, however it came to have none, is never pruned.
@Test(.timeLimit(.minutes(1)))
func aRecordWithNoLastRunningSecondIsNeverPruned() throws {
  let scene = try ClientFleet()
  let spec = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start)
  try scene.database.withConnection {
    try $0.run(
      "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at, runnable_until) VALUES (?1, ?2, 0, NULL)",
      .text(spec.jobID), .blob(spec.signed))
  }
  let jobs = SubmittedJobs(database: scene.database)
  #expect(try jobs.prune(at: Fleet.start + 3_650 * day, retainingFor: day) == 0)
  #expect(try jobs.spec(of: spec.jobID) == spec.signed)
}

/// One prune removes at most ``SubmittedJobs/pruneBatch`` records, the oldest first, so a submit is never held up by
/// a long backlog.
@Test(.timeLimit(.minutes(1)))
func pruningTakesABoundedBatchOfTheOldestRecords() throws {
  let scene = try ClientFleet()
  let spec = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start).signed
  let count = SubmittedJobs.pruneBatch + 1
  try insert(
    (0..<count).map { (String(format: "%064x", count - $0), spec, Fleet.start + Int64($0)) },
    lastRunning: lastRunnableSecond(expiringAt: Fleet.start, maxRuntimeSeconds: 30), in: scene.database)
  let jobs = SubmittedJobs(database: scene.database)
  let now = Fleet.start + 90 * day
  #expect(try jobs.prune(at: now, retainingFor: day) == SubmittedJobs.pruneBatch)
  #expect(try jobIDs(in: scene.database) == [String(format: "%064x", 1)])
  #expect(try jobs.prune(at: now, retainingFor: day) == 1)
}

/// Records of jobs that could still run, however many and however old, never hold up a newer record that may go.
@Test(.timeLimit(.minutes(1)))
func recordsThatMayNotGoNeverHoldUpANewerOneThatMay() throws {
  let scene = try ClientFleet()
  let running = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start, maxRuntimeSeconds: 3_650 * day)
  let longRunning = lastRunnableSecond(expiringAt: Fleet.start, maxRuntimeSeconds: 3_650 * day)
  try insert(
    (0..<SubmittedJobs.pruneBatch).map { (String(format: "%064x", $0 + 1), running.signed, Int64($0)) },
    lastRunning: longRunning, in: scene.database)
  let ended = try recordedSpec(in: scene.fleet, expiringAt: Fleet.start)
  let jobs = SubmittedJobs(database: scene.database)
  try jobs.record(ended, at: Fleet.start)
  #expect(try jobs.prune(at: Fleet.start + 90 * day, retainingFor: day) == 1)
  #expect(try jobs.spec(of: ended.jobID) == nil)
  #expect(try jobIDs(in: scene.database).count == SubmittedJobs.pruneBatch)
}

/// Records made before the client kept each one's last running second get it from their specs, a bounded batch at
/// each prune, the oldest first; until then they have none, and are never pruned.
@Test(.timeLimit(.minutes(1)))
func recordsMadeBeforeTheirLastRunningSecondWasKeptAreFilledInWhenPruning() throws {
  let directory = try TemporaryDirectory()
  let fleet = try Fleet()
  let earlier = DatabaseKind(
    name: ClientDatabase.kind.name, applicationID: ClientDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + RosterStore.migrations
      + Array(ClientDatabase.clientMigrations.prefix(2)))
  let ended = try fleet.unsealedJobSpec(expiringAt: Fleet.start)
  let running = try fleet.unsealedJobSpec(expiringAt: Fleet.start, maxRuntimeSeconds: 3_650 * day)
  let endedID = try SignedObject(parsing: ended).contentHash.lowercaseHex
  let runningID = try SignedObject(parsing: running).contentHash.lowercaseHex
  let unreadableID = String(repeating: "ab", count: 32)
  let backlog = (0..<SubmittedJobs.pruneBatch).map { String(format: "%064x", $0 + 1) }
  do {
    let database = try StateDatabase.open(earlier, in: directory.path, at: Fleet.start)
    try database.withConnection { connection throws in
      let recent: Int64 = Fleet.start + 89 * day + 1
      var rows: [(String, Data, Int64)] = [
        (endedID, ended, 2), (runningID, running, 3), (unreadableID, Data([1]), 4),
      ]
      rows += backlog.map { id -> (String, Data, Int64) in (id, ended, recent) }
      for (id, spec, recordedAt) in rows {
        try connection.run(
          "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at) VALUES (?1, ?2, ?3)", .text(id),
          .blob(spec),
          .integer(recordedAt))
      }
    }
  }
  let database = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start + 1)
  #expect(try unfilled(in: database).count == SubmittedJobs.pruneBatch + 3)
  #expect(try runnableUntil(of: endedID, in: database) == .some(nil))

  let jobs = SubmittedJobs(database: database)
  let now = Fleet.start + 90 * day
  // The oldest are filled in first: the ended one goes at once; the rest stay, the backlog within the retention.
  #expect(try jobs.prune(at: now, retainingFor: day) == 1)
  #expect(try jobs.spec(of: endedID) == nil)
  #expect(
    try runnableUntil(of: runningID, in: database)
      == lastRunnableSecond(expiringAt: Fleet.start, maxRuntimeSeconds: 3_650 * day))
  #expect(try runnableUntil(of: unreadableID, in: database) == .some(nil))
  #expect(
    try unfilled(in: database)
      == [backlog[backlog.count - 1], backlog[backlog.count - 2], backlog[backlog.count - 3]].sorted())
  #expect(try jobs.prune(at: now, retainingFor: day) == 0)
  #expect(try unfilled(in: database).isEmpty)
  #expect(try jobIDs(in: database) == ([runningID, unreadableID] + backlog).sorted())
}

/// Each row as it would have been recorded, with `lastRunning` as its last running second.
private func insert(
  _ rows: [(String, Data, Int64)], lastRunning: Int64, in database: Database
) throws {
  try database.withConnection { connection in
    for (id, spec, recordedAt) in rows {
      try connection.run(
        "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at, runnable_until) VALUES (?1, ?2, ?3, ?4)",
        .text(id), .blob(spec), .integer(recordedAt), .integer(lastRunning))
    }
  }
}

private func jobIDs(in database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT job_id FROM submitted_jobs ORDER BY job_id") { try $0.text(0) }
  }
}

private func unfilled(in database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows("SELECT job_id FROM submitted_jobs_unfilled ORDER BY job_id") { try $0.text(0) }
  }
}

/// The record's last running second: nil for no record, `.some(nil)` for a record with none.
private func runnableUntil(of jobID: String, in database: Database) throws -> Int64?? {
  try database.withConnection { connection in
    try connection.row("SELECT runnable_until FROM submitted_jobs WHERE job_id = ?1", [.text(jobID)]) {
      try $0.optionalInteger(0)
    }
  }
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
