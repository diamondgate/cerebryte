import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

// The worker agent records a job spec or cancel against replay in the same transaction as the attempt or the
// obeyed cancel it allows (docs/spec/worker.md), through `commit(_:recording:)`. A crash between the two must not
// leave one without the other.

/// The replay records of a worker database, written only inside the caller's transactions.
private final class Transactions: @unchecked Sendable {
  let store = InMemoryReplayStore()
  private(set) var inserts = 0

  /// The replay insert of one transaction; `rolledBack` stands for a transaction that fails, recording nothing.
  func insert(rolledBack: Bool = false) -> (ReplayKey, Date, Date) throws -> Bool {
    { key, retainUntil, now in
      self.inserts += 1
      if rolledBack { throw RolledBack() }
      return self.store.insert(key, retainUntil: retainUntil, at: now)
    }
  }

  /// The replay insert of a transaction that succeeds, but whose transaction then rolls back: the record never
  /// reaches the store.
  func insertThenRollBack() -> (ReplayKey, Date, Date) throws -> Bool {
    { key, retainUntil, now in
      self.inserts += 1
      return InMemoryReplayStore().insert(key, retainUntil: retainUntil, at: now)
    }
  }

  struct RolledBack: Error {}
}

/// The verifier keeps nothing of a commit itself: if the caller's transaction rolls back after the insert
/// succeeded, the same offer or cancel is checked and recorded again as new.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTransactionRolledBackAfterTheInsertRecordsNothing() throws {
  let fleet = try Fleet()
  let transactions = Transactions()
  let worker = fleet.worker(try fleet.tieredRoster(), replayStore: transactions.store)
  let spec = try fleet.spec()
  try worker.commit(try worker.admit(spec), recording: transactions.insertThenRollBack())
  let job = try worker.admit(spec)
  #expect(!job.isRepeat)
  try worker.commit(job, recording: transactions.insert())
  expectRefusal(.object(.replayed)) { try worker.admit(spec) }

  let target = CancelTarget(jobID: job.jobID, submitter: job.submitter, jobClass: job.schedule.jobClass)
  let cancel = try fleet.cancel(job.jobID)
  try worker.commit(try worker.checkCancel(cancel, for: target), recording: transactions.insertThenRollBack())
  let obeyed = try worker.checkCancel(cancel, for: target)
  #expect(!obeyed.isRedelivery)
  try worker.commit(obeyed, recording: transactions.insert())
  expectCancelRefusal(.object(.replayed)) { try worker.checkCancel(cancel, for: target) }
  #expect(transactions.inserts == 4)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSpecIsRecordedInTheCallersTransaction() throws {
  let fleet = try Fleet()
  let transactions = Transactions()
  let worker = fleet.worker(try fleet.tieredRoster(), replayStore: transactions.store)
  let spec = try fleet.spec()

  // A transaction that rolls back records nothing, so the same offer can be admitted and recorded again.
  expectRefusal(.object(.replayStoreUnavailable)) {
    try worker.commit(try worker.admit(spec), recording: transactions.insert(rolledBack: true))
  }
  let job = try worker.admit(spec)
  try worker.commit(job, recording: transactions.insert())
  #expect(transactions.inserts == 2)
  expectRefusal(.object(.replayed)) { try worker.admit(spec) }

  // A later attempt was recorded with the first: its transaction records no replay entry.
  let repeated = try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: false))
  try worker.commit(repeated, recording: transactions.insert())
  #expect(transactions.inserts == 2)

  // A copy recorded first makes this one a replay.
  let other = try fleet.spec()
  let first = try worker.admit(other)
  let second = try worker.admit(try mirrored(other))
  try worker.commit(first, recording: transactions.insert())
  expectRefusal(.object(.replayed)) { try worker.commit(second, recording: transactions.insert()) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCancelIsRecordedInTheCallersTransaction() throws {
  let fleet = try Fleet()
  let transactions = Transactions()
  let worker = fleet.worker(try fleet.tieredRoster(), replayStore: transactions.store)
  let job = try worker.admit(try fleet.spec())
  var target = CancelTarget(jobID: job.jobID, submitter: job.submitter, jobClass: job.schedule.jobClass)
  let cancel = try fleet.cancel(job.jobID)

  expectCancelRefusal(.object(.replayStoreUnavailable)) {
    try worker.commit(
      try worker.checkCancel(cancel, for: target), recording: transactions.insert(rolledBack: true))
  }
  let obeyed = try worker.checkCancel(cancel, for: target)
  try worker.commit(obeyed, recording: transactions.insert())
  #expect(transactions.inserts == 2)
  expectCancelRefusal(.object(.replayed)) { try worker.checkCancel(cancel, for: target) }

  // Delivered again, it was recorded with the first: nothing more to record.
  target.obeyedCancel = obeyed.contentHash
  try worker.commit(try worker.checkCancel(cancel, for: target), recording: transactions.insert())
  #expect(transactions.inserts == 2)
}
