import CerebryteAPI
import CerebryteClient
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteSessionClient
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import cerebryte

// The `cerebryte` commands against a coordinator listening on a loopback port, over the production carrier: each
// command's text and JSON output and exit status (docs/cli.md).

// MARK: whoami

@Test(.timeLimit(.minutes(1)))
func whoamiShowsTheIdentityItsRosterAndTheClockOffset() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let text = await scene.run(["whoami"], at: coordinator)
    #expect(text.status == 0)
    #expect(text.error.isEmpty)
    let lines = text.output.split(separator: "\n").map(String.init)
    #expect(
      lines == [
        "identity_id: laptop-2", "kind: operator-device", "status: active",
        "key_protection: mldsa software, ecdsa software", "roster_version: 3",
        "roster_checkpoint: 0 s old, bound 86400 s", "coordinator: coordinator-1", "clock_offset_seconds: 0",
        "clock_offset_bound_seconds: 1",
      ])

    let json = await scene.run(["whoami", "--json"], at: coordinator)
    #expect(json.status == 0)
    let object = try json.json
    #expect(object["identity_id"] as? String == "laptop-2")
    #expect(object["kind"] as? String == "operator-device")
    #expect(object["roster_version"] as? Int == 3)
    #expect(object["clock_offset_seconds"] as? Int == 0)
    #expect(object["clock_offset_bound_seconds"] as? Int == 1)
    #expect(object["checkpoint_bound_seconds"] as? Int == 86_400)
    #expect(object["key_protection"] as? [String: String] == ["mldsa": "software", "ecdsa": "software"])
  }
}

/// The warning, once per session opened, on standard error: from a clock further off than
/// `--clock-offset-warning-seconds`, 5 by default, with the bound the handshake showed.
@Test(.timeLimit(.minutes(1)))
func whoamiWarnsWhenTheClocksAreFurtherApartThanTheBound() async throws {
  let scene = try await CommandScene(coordinatorClockOffset: 45)
  try await serving(scene) { coordinator in
    let warned = await scene.run(["whoami"], at: coordinator)
    #expect(warned.status == 0)
    #expect(warned.output.contains("clock_offset_seconds: 45\nclock_offset_bound_seconds: 1\n"))
    #expect(
      warned.error
        == "cerebryte: clock_offset: the coordinator's clock is 45 s from this one (bound 1 s), more than 5 s; "
        + "check both clocks\n")
    let within = await scene.run(["whoami", "--clock-offset-warning-seconds", "60"], at: coordinator)
    #expect(within.status == 0)
    #expect(within.error.isEmpty)
    for bound in ["1", "121"] {
      let refused = await scene.run(["whoami", "--clock-offset-warning-seconds", bound], at: coordinator)
      #expect(refused.status == 2)
      #expect(refused.output.isEmpty)
      #expect(refused.error.contains("--clock-offset-warning-seconds must be 2 to 120."))
    }
    #expect(await scene.run(["whoami", "--clock-offset-warning-seconds", "2"], at: coordinator).status == 0)
  }
}

/// The command times its handshake on the environment's monotonic clock: one slow in coming, by it, widens the bound
/// whoami shows, and a coordinator 1 s ahead then shows as 0 within 3 s.
@Test(.timeLimit(.minutes(1)))
func whoamiShowsTheBoundASlowHandshakeWidens() async throws {
  let scene = try await CommandScene(coordinatorClockOffset: 1, handshakeTakes: .seconds(3))
  try await serving(scene) { coordinator in
    let ran = await scene.run(["whoami"], at: coordinator)
    #expect(ran.status == 0)
    #expect(ran.output.hasSuffix("clock_offset_seconds: 0\nclock_offset_bound_seconds: 3\n"))
  }
}

/// Every command that opens a session warns of the clock offset, as `whoami` does, at the default of 5 s; one off by
/// less does not.
@Test(.timeLimit(.minutes(1)), arguments: [(6, true), (4, false)] as [(TimeInterval, Bool)])
func everyCommandThatOpensASessionWarnsOfTheClockOffset(offset: TimeInterval, warns: Bool) async throws {
  let scene = try await CommandScene(coordinatorClockOffset: offset)
  let warning =
    "cerebryte: clock_offset: the coordinator's clock is \(Int(offset)) s from this one (bound 1 s), more than 5 s; "
    + "check both clocks\n"
  try await serving(scene) { coordinator in
    let submitted = await scene.run(["submit"], at: coordinator)
    #expect(submitted.error.hasPrefix(warns ? warning : "") && submitted.error.contains(warning) == warns)
    let id = try jobID(in: submitted.output)
    for arguments in [["jobs"], ["status", id], ["policy"], ["metrics"], ["cancel", id]] {
      let ran = await scene.run(arguments, at: coordinator)
      #expect(ran.status == 0, "\(arguments)")
      #expect(ran.error == (warns ? warning : ""), "\(arguments)")
    }
    let quieter = await scene.run(["jobs", "--clock-offset-warning-seconds", "10"], at: coordinator)
    #expect(quieter.status == 0)
    #expect(quieter.error.isEmpty)
  }
}

// MARK: submit, status, jobs, cancel

@Test(.timeLimit(.minutes(1)))
func submitPrintsTheJobIDAndTheNodesItIsSealedTo() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let submitted = await scene.run(["submit", "--run-seconds", "1"], at: coordinator)
    #expect(submitted.status == 0)
    let lines = submitted.output.split(separator: "\n").map(String.init)
    let id = try jobID(in: submitted.output)
    #expect(id.count == 64)
    #expect(lines.contains("state: queued"))
    #expect(lines.contains("sealed_to: mac-1"))
    #expect(lines.contains("left_out: mac-2 (no_valid_prekey)"))
    let job = try await scene.queue.job(id, for: CommandScene.client)
    #expect(job.submitter == CommandScene.client)

    let json = await scene.run(["submit", "--json", "--band", "interactive"], at: coordinator)
    #expect(json.status == 0)
    let object = try json.json
    #expect(object["state"] as? String == "queued")
    #expect(object["band"] as? String == "interactive")
    #expect(object["submitter"] as? String == CommandScene.client)
    #expect((object["job_id"] as? String)?.count == 64)
  }
}

@Test(.timeLimit(.minutes(1)))
func submitWaitPollsUntilTheJobEndsAndShowsItsVerifiedResult() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    async let worked: Void = {
      while (try? await scene.work()) == nil { try await Task.sleep(for: .milliseconds(20)) }
    }()
    let waited = await scene.run(["submit", "--wait", "--exit-code", "3"], at: coordinator)
    try await worked
    #expect(waited.status == 0)
    #expect(waited.output.contains("state: succeeded"))
    #expect(waited.output.contains("result: verified, signed by mac-1 for attempt 1: succeeded, exit code 0"))
  }
}

@Test(.timeLimit(.minutes(1)))
func statusCallsAResultVerifiedOnlyOnceTheWorkersSignatureChecksOut() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    let queued = await scene.run(["status", id], at: coordinator)
    #expect(queued.status == 0)
    #expect(queued.output.contains("state: queued"))
    #expect(queued.output.contains("result: none"))
    #expect(await scene.run(["status", id, "--json"], at: coordinator).error == "{\"result\":null}\n")
    try await scene.work()

    let text = await scene.run(["status", id], at: coordinator)
    #expect(text.status == 0)
    #expect(text.output.contains("state: succeeded"))
    #expect(text.output.contains("attempt 1: mac-1 succeeded"))
    #expect(text.output.contains("result: verified, signed by mac-1 for attempt 1: succeeded, exit code 0"))

    let json = await scene.run(["status", id, "--json"], at: coordinator)
    #expect(json.status == 0)
    let object = try json.json
    #expect(object["result_object"] is String)
    let verdict = try #require(try json.errorJSON.first?["result"] as? [String: Any])
    #expect(verdict["verdict"] as? String == "verified")
    #expect(verdict["roster_refreshed"] as? Bool == true)
    #expect(verdict["roster_refresh_failure"] == nil)
    #expect(verdict["node"] as? String == Fleet.mac)
    #expect(verdict["attempt"] as? Int == 1)
    #expect(verdict["outcome"] as? String == "succeeded")
    #expect(verdict["exit_code"] as? Int == 0)
    #expect(try json.errorJSON.count == 1)
  }
}

/// A coordinator that serves a result the worker never signed, as one taken over could, is not believed.
@Test(.timeLimit(.minutes(1)))
func statusMarksAResultThatDoesNotVerifyUnverified() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    let (_, attempt) = try await scene.work(outcome: .failed, exitCode: 1)
    // Signed by a key the roster does not list for mac-1, claiming success.
    let forged = try scene.fleet.sign(
      .attemptResult,
      body: try JSONEncoder().encode(
        ResultBody(jobID: id, attempt: attempt, outcome: .succeeded, exitCode: 0)),
      by: Fleet.mac, lifetime: 300, signingKey: try SoftwareCompositeSigningKey())
    try scene.coordinatorDatabase.withConnection { connection in
      try connection.execute("DROP TRIGGER attempts_ended_are_final")
      try connection.run(
        "UPDATE attempts SET result_object = ?1 WHERE job_id = ?2", .blob(forged),
        .blob(try #require(Data(lowercaseHex: id, count: 32))))
    }
    let text = await scene.run(["status", id], at: coordinator)
    #expect(text.status == 0)
    #expect(text.output.contains("result: unverified (invalid_signature)"))
    #expect(!text.output.contains("verified, signed by"))

    let json = await scene.run(["status", id, "--json"], at: coordinator)
    #expect(json.status == 0)
    let verdict = try #require(try json.errorJSON.first?["result"] as? [String: Any])
    #expect(verdict["verdict"] as? String == "unverified")
    #expect(verdict["reason"] as? String == "invalid_signature")
  }
}

/// The directory read before a verdict is asked again under --poll-retries. If it still fails, the result is
/// judged under the roster held, which the session found fresh, and the verdict says the roster was not refreshed;
/// the command does not fail for that read alone.
@Test(.timeLimit(.minutes(1)))
func aVerdictWhoseDirectoryReadFailsIsJudgedUnderTheRosterHeld() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    try await scene.work()
    // The finish, the job, then the directory read.
    let losing: @Sendable (CoordinatorAddress, Logger) -> any SessionCarrier & EnrollmentTransport = {
      address, _ in LosingCarrier(address, losingExchange: 3)
    }
    let unrefreshed = await scene.run(
      ["status", id, "--poll-retries", "0"], at: coordinator, carrier: losing)
    #expect(unrefreshed.status == 0, "\(unrefreshed.error)")
    #expect(unrefreshed.output.contains("result: verified, signed by mac-1"))
    #expect(
      unrefreshed.output.contains(
        "roster: not refreshed (coordinator_unreachable); the result was judged under the roster held, version "
      ))

    let retried = await scene.run(["status", id, "--poll-retries", "1"], at: coordinator, carrier: losing)
    #expect(retried.status == 0)
    #expect(retried.output.contains("result: verified, signed by mac-1"))
    #expect(!retried.output.contains("roster:"))

    let json = await scene.run(
      ["status", id, "--json", "--poll-retries", "0"], at: coordinator, carrier: losing)
    #expect(json.status == 0)
    let verdict = try #require(try json.errorJSON.first?["result"] as? [String: Any])
    #expect(verdict["verdict"] as? String == "verified")
    #expect(verdict["roster_refreshed"] as? Bool == false)
    #expect(verdict["roster_refresh_failure"] as? String == "coordinator_unreachable")

    // At the end of --wait: the job ran before the first poll, whose directory read is lost.
    let waited = await scene.run(
      ["submit", "--wait", "--poll-retries", "0"], at: coordinator,
      carrier: { address, _ in HookedCarrier(address, after: 3, losing: [5]) { try await scene.work() } })
    #expect(waited.status == 0, "\(waited.error)")
    #expect(waited.output.contains("result: verified, signed by mac-1"))
    #expect(waited.output.contains("roster: not refreshed (coordinator_unreachable)"))
  }
  #expect(
    await scene.run(["status", String(repeating: "a", count: 64), "--poll-retries", "11"], at: nil).status
      == 2)
}

/// A result is judged against the spec this client recorded when it submitted the job. With no such record, as for a
/// job submitted from another state directory, nothing can say whom it was sealed to, so it is not called verified.
@Test(.timeLimit(.minutes(1)))
func aResultOfAJobThisClientHoldsNoSpecOfIsUnverified() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    try await scene.work()
    try StateDatabase.open(ClientDatabase.kind, in: scene.state.path, at: Fleet.start).withConnection {
      try $0.run("DELETE FROM submitted_jobs")
    }
    let text = await scene.run(["status", id], at: coordinator)
    #expect(text.status == 0)
    // Not the worker's signature at fault: the client has nothing to judge the result against.
    #expect(
      text.output.contains(
        "result: unverified (job_spec_not_held): this client could not verify it; do not trust it\n"))
  }
}

/// `submit` prunes, once it has recorded its own job's spec, the records of jobs that can no longer run and were
/// recorded longer ago than the retention: `--job-spec-retention-days`, else `CEREBRYTE_JOB_SPEC_RETENTION_DAYS`,
/// else 90 days. With `--verbose` it logs how many it pruned.
@Test(.timeLimit(.minutes(1)))
func submitPrunesTheRecordsOfJobsThatCanNoLongerRunOnceTheirRetentionHasPassed() async throws {
  let scene = try await CommandScene()
  let day: Int64 = 86_400
  let ended = try scene.fleet.unsealedJobSpec(expiringAt: Fleet.start - 99 * day)
  let recent = try scene.fleet.unsealedJobSpec(expiringAt: Fleet.start - 2 * day)
  // Recorded long ago, and could still be running.
  let running = try scene.fleet.unsealedJobSpec(expiringAt: Fleet.start, maxRuntimeSeconds: 2 * day)
  try recordSpecs(
    [(ended, Fleet.start - 100 * day), (recent, Fleet.start - 3 * day), (running, 0)], in: scene)
  let seeded = try [ended, recent, running].map { try SignedObject(parsing: $0).contentHash.lowercaseHex }
  try await serving(scene) { coordinator in
    let longer = await scene.run(
      ["submit", "--verbose"], at: coordinator, variables: [JobSpecRetention.variable: "3650"])
    #expect(longer.status == 0, "\(longer.error)")
    #expect(!longer.error.contains("job_specs_pruned"))
    #expect(try recordedJobIDs(in: scene).isSuperset(of: seeded))

    let byDefault = await scene.run(["submit", "--verbose"], at: coordinator)
    #expect(byDefault.status == 0, "\(byDefault.error)")
    #expect(byDefault.error.contains("info job_specs_pruned count=1 retention_days=90\n"))
    #expect(try !recordedJobIDs(in: scene).contains(seeded[0]))

    let shorter = await scene.run(
      ["submit", "--verbose", "--job-spec-retention-days", "1"], at: coordinator,
      variables: [JobSpecRetention.variable: "3650"])
    #expect(shorter.status == 0, "\(shorter.error)")
    #expect(shorter.error.contains("info job_specs_pruned count=1 retention_days=1\n"))
    let left = try recordedJobIDs(in: scene)
    #expect(left.count == 4)
    #expect(!left.contains(seeded[1]))
    #expect(left.contains(seeded[2]))
  }
}

/// The retention is 1 to 3650 days, from the option or the environment variable; a value out of range, or one that
/// is not a whole number of days, is refused before anything is opened or sent, saying why. The option wins over the
/// variable, and an empty variable is none.
@Test(.timeLimit(.minutes(1)))
func aJobSpecRetentionOutOfRangeIsRefused() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    for days in ["0", "3651"] {
      let refused = await scene.run(["whoami", "--job-spec-retention-days", days], at: coordinator)
      #expect(refused.status == 2)
      #expect(refused.output.isEmpty)
      #expect(refused.error.contains("--job-spec-retention-days must be 1 to 3650."))
    }
    for value in ["0", "3651", "-1", "+5", " 5", "5d", "ninety", "99999999999999999999"] {
      let refused = await scene.run(
        ["whoami"], at: coordinator, variables: [JobSpecRetention.variable: value])
      #expect(refused.status == 2, "\(value)")
      #expect(refused.output.isEmpty)
      #expect(
        refused.error
          == "cerebryte: $CEREBRYTE_JOB_SPEC_RETENTION_DAYS must be a whole number of days, 1 to 3650\n")
    }
    for days in ["1", "3650"] {
      #expect(await scene.run(["whoami", "--job-spec-retention-days", days], at: coordinator).status == 0)
      #expect(
        await scene.run(["whoami"], at: coordinator, variables: [JobSpecRetention.variable: days]).status == 0
      )
    }
    #expect(
      await scene.run(["whoami"], at: coordinator, variables: [JobSpecRetention.variable: ""]).status == 0)
    let overridden = await scene.run(
      ["whoami", "--job-spec-retention-days", "90"], at: coordinator,
      variables: [JobSpecRetention.variable: "0"])
    #expect(overridden.status == 0, "\(overridden.error)")
  }
}

/// Pruning trusts this client's clock only as far as the session hello the coordinator took: a submit whose session
/// never opens, here for a clock too far ahead, prunes nothing.
@Test(.timeLimit(.minutes(1)))
func submitPrunesNothingBeforeItsSessionOpens() async throws {
  let scene = try await CommandScene()
  let ended = try scene.fleet.unsealedJobSpec(expiringAt: Fleet.start - 99 * 86_400)
  try recordSpecs([(ended, Fleet.start - 100 * 86_400)], in: scene)
  let seeded = try recordedJobIDs(in: scene)
  scene.clock.advance(by: 1_000)
  try await serving(scene) { coordinator in
    let refused = await scene.run(["submit", "--verbose"], at: coordinator)
    #expect(refused.status == 1)
    #expect(refused.error.contains("refused: not_yet_valid"))
    #expect(!refused.error.contains("job_specs_pruned"))
    #expect(seeded.count == 1)
    let left = try recordedJobIDs(in: scene)
    #expect(left == seeded)
  }
}

/// A prune that fails leaves every record as it was, is logged as a warning, and does not stop the job being sent.
@Test(.timeLimit(.minutes(1)))
func aPruneThatFailsIsLoggedAndTheJobIsSubmittedAllTheSame() async throws {
  let scene = try await CommandScene()
  let ended = try scene.fleet.unsealedJobSpec(expiringAt: Fleet.start - 99 * 86_400)
  try recordSpecs([(ended, Fleet.start - 100 * 86_400)], in: scene)
  try StateDatabase.open(ClientDatabase.kind, in: scene.state.path, at: Fleet.start).withConnection {
    try $0.execute(
      "CREATE TRIGGER submitted_jobs_no_delete BEFORE DELETE ON submitted_jobs BEGIN SELECT RAISE(ABORT, 'held'); END"
    )
  }
  let before = try recordedJobIDs(in: scene)
  try await serving(scene) { coordinator in
    let submitted = await scene.run(["submit"], at: coordinator)
    #expect(submitted.status == 0, "\(submitted.error)")
    let id = try jobID(in: submitted.output)
    #expect(submitted.error.contains("warning job_specs_prune_failed error="))
    #expect(!submitted.error.contains("job_specs_pruned"))
    let after = try recordedJobIDs(in: scene)
    #expect(after == before.union([id]))
    #expect(submitted.output.contains("state: queued\n"))
  }
}

/// Records each spec in the client's database as if it had been submitted at its time by a client from before it
/// kept each record's last running second, which pruning then fills in.
private func recordSpecs(_ specs: [(spec: Data, at: Int64)], in scene: CommandScene) throws {
  try StateDatabase.open(ClientDatabase.kind, in: scene.state.path, at: Fleet.start).withConnection {
    connection in
    for (spec, at) in specs {
      let id = try SignedObject(parsing: spec).contentHash.lowercaseHex
      try connection.run(
        "INSERT INTO submitted_jobs (job_id, job_spec, recorded_at) VALUES (?1, ?2, ?3)", .text(id),
        .blob(spec),
        .integer(at))
      try connection.run("INSERT INTO submitted_jobs_unfilled (job_id) VALUES (?1)", .text(id))
    }
  }
}

private func recordedJobIDs(in scene: CommandScene) throws -> Set<String> {
  Set(
    try StateDatabase.open(ClientDatabase.kind, in: scene.state.path, at: Fleet.start).withConnection {
      try $0.rows("SELECT job_id FROM submitted_jobs") { try $0.text(0) }
    })
}

private func recordedLastRunningSeconds(in scene: CommandScene) throws -> [Int64?] {
  try StateDatabase.open(ClientDatabase.kind, in: scene.state.path, at: Fleet.start).withConnection {
    try $0.rows("SELECT runnable_until FROM submitted_jobs") { try $0.optionalInteger(0) }
  }
}

/// Carries every call to the coordinator, and runs `hook` once the coordinator answered exchange `after`, before
/// the client reads the answer.
private final class HookedCarrier: SessionCarrier, EnrollmentTransport {
  private let inner: APICarrier<Client>
  private let after: Int
  private let losing: Set<Int>
  private let hook: @Sendable () async throws -> Void
  private let exchanges = Mutex(0)

  /// - Parameter losing: the exchanges whose answers are lost once the coordinator took them, counted from 1.
  init(
    _ address: CoordinatorAddress, after: Int, losing: Set<Int> = [],
    hook: @escaping @Sendable () async throws -> Void
  ) {
    inner = APICarrier(address: address, logger: Logger(label: "test"))
    self.after = after
    self.losing = losing
    self.hook = hook
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await inner.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await inner.responder() }
  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { try await inner.open(hello) }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    let answer = try await inner.exchange(frame)
    let number = exchanges.withLock { count in
      count += 1
      return count
    }
    if number == after { try await hook() }
    if losing.contains(number) { throw URLError(.networkConnectionLost) }
    return answer
  }

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { await inner.send(call) }
}

/// A node revoked since it signed is not believed, even within one session opened before the roster that revokes it:
/// the client reads the directory before it judges a result.
@Test(.timeLimit(.minutes(1)))
func aResultByANodeRevokedSinceIsUnverifiedOnceTheDirectorySaysSo() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    // The finish, the directory request, then the submission: once it is answered, mac-1 runs the job and is
    // revoked, all before the client's first poll.
    let waited = await scene.run(
      ["submit", "--wait"], at: coordinator,
      carrier: { address, _ in
        HookedCarrier(address, after: 3) {
          try await scene.work()
          try await scene.set(Fleet.mac, to: .revoked)
        }
      })
    #expect(waited.status == 0)
    #expect(waited.output.contains("state: succeeded"))
    #expect(waited.output.contains("result: unverified (signer_not_active)"))
  }
}

@Test(.timeLimit(.minutes(1)))
func jobsListsYourJobsAPageAtATime() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let first = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    let second = try jobID(in: await scene.run(["submit", "--band", "ci"], at: coordinator).output)
    let all = await scene.run(["jobs"], at: coordinator)
    #expect(all.status == 0)
    // Submitted in the same second: in job id order.
    let rows = Set(all.output.split(separator: "\n").map(String.init))
    #expect(
      rows == [
        "\(first)  queued  batch  cerebryte.diagnostic  2027-01-15T08:00:00Z",
        "\(second)  queued  ci  cerebryte.diagnostic  2027-01-15T08:00:00Z",
      ])

    let page = await scene.run(["jobs", "--limit", "1"], at: coordinator)
    let paged = page.output.split(separator: "\n").map(String.init)
    #expect(paged.count == 2)
    let cursor = try #require(paged.last?.split(separator: " ").last.map(String.init))
    #expect(paged.last?.hasPrefix("next_cursor: ") == true)
    let next = await scene.run(["jobs", "--limit", "1", "--cursor", cursor], at: coordinator)
    let pages = [paged.first, next.output.split(separator: "\n").first.map(String.init)].compactMap { $0 }
    #expect(Set(pages) == rows)

    let filtered = await scene.run(["jobs", "--band", "ci", "--json"], at: coordinator)
    #expect(filtered.status == 0)
    let jobs = try #require(try filtered.json["jobs"] as? [[String: Any]])
    #expect(jobs.map { $0["job_id"] as? String } == [second])

    let none = await scene.run(["jobs", "--state", "succeeded"], at: coordinator)
    #expect(none.output == "no jobs\n")
    for bad in [["--limit", "0"], ["--limit", "101"], ["--state", "done"]] {
      #expect(await scene.run(["jobs"] + bad, at: coordinator).status == 2)
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelCancelsAQueuedJob() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    let canceled = await scene.run(["cancel", id], at: coordinator)
    #expect(canceled.status == 0)
    #expect(canceled.output.hasPrefix("job_id: \(id)\nstate: canceled ("))

    let other = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    let json = await scene.run(["cancel", other, "--json"], at: coordinator)
    #expect(json.status == 0)
    let object = try json.json
    #expect(object["state"] as? String == "canceled")

    let unknown = await scene.run(["cancel", String(repeating: "0", count: 64)], at: coordinator)
    #expect(unknown.status == 1)
    #expect(unknown.output.isEmpty)
    #expect(unknown.error == "cerebryte: refused: not_found (HTTP 404)\n")
    let urgent = await scene.run(["submit", "--band", "urgent"], at: coordinator)
    #expect(urgent.status == 2)
    #expect(urgent.error.hasPrefix("cerebryte: the job is refused: "))
    #expect(await scene.run(["cancel", "not-a-job"], at: coordinator).status == 2)
    #expect(await scene.run(["status", String(repeating: "A", count: 64)], at: coordinator).status == 2)
  }
}

@Test(.timeLimit(.minutes(1)))
func policyShowsEverySettingInForce() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let text = await scene.run(["policy"], at: coordinator)
    #expect(text.status == 0)
    let lines = text.output.split(separator: "\n").map(String.init)
    #expect(lines.first == "roster_version: 3")
    #expect(lines.contains("tuning: none; every setting is its default"))
    #expect(lines.contains { $0.hasPrefix("offer_timeout_seconds: ") })
    #expect(lines.contains { $0.hasPrefix("retry_backoff_seconds: [") })
    #expect(lines.count == 14)

    let json = await scene.run(["policy", "--json"], at: coordinator)
    #expect(json.status == 0)
    let object = try json.json
    #expect(object["roster_version"] as? Int == 3)
    #expect(object["effective"] is [String: Any])
  }
}

/// The coordinator's series as Prometheus text by default, or as the API's JSON.
@Test(.timeLimit(.minutes(1)))
func metricsPrintsTheCoordinatorsSeriesInEitherFormat() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    for arguments in [["metrics"], ["metrics", "--format", "text"]] {
      let text = await scene.run(arguments, at: coordinator)
      #expect(text.status == 0, "\(arguments)")
      #expect(text.error.isEmpty)
      let lines = text.output.split(separator: "\n", omittingEmptySubsequences: false)
      #expect(lines.contains("# TYPE cerebryte_handshakes_total counter"), "\(arguments)")
      #expect(lines.contains { $0.hasPrefix("cerebryte_handshakes_total{result=\"opened\"} ") })
      #expect(lines.last == "")
      #expect(!lines.dropLast().contains(""))
    }
    for arguments in [
      ["metrics", "--format", "json"], ["metrics", "--json"], ["metrics", "--json", "--format", "json"],
    ] {
      let json = await scene.run(arguments, at: coordinator)
      #expect(json.status == 0, "\(arguments)")
      let object = try json.json
      let process = try #require(object["process"] as? [String: Any])
      #expect(process["role"] as? String == "coordinator")
      let families = try #require(object["families"] as? [[String: Any]])
      #expect(families.contains { $0["name"] as? String == "cerebryte_handshakes_total" })
    }
  }
}

/// Two formats asked for at once, or one there is not, is a usage error, and nothing is sent.
@Test(.timeLimit(.minutes(1)))
func metricsRefusesAFormatItCannotPrint() async throws {
  let scene = try await CommandScene()
  for arguments in [["metrics", "--json", "--format", "text"], ["metrics", "--format", "openmetrics"]] {
    let ran = await scene.run(arguments, at: "http://127.0.0.1:1")
    #expect(ran.status == 2, "\(arguments)")
    #expect(ran.output.isEmpty)
    #expect(!ran.error.contains("coordinator_unreachable"))
  }
}

/// Without metrics.read in the roster, the coordinator refuses, and nothing is printed.
@Test(.timeLimit(.minutes(1)))
func metricsWithoutTheGrantIsRefused() async throws {
  let scene = try await CommandScene()
  try await scene.publish { document in
    for index in document.roles.indices where document.roles[index].name == "policy-reader" {
      document.roles[index].grants.removeAll { $0.permission == "metrics.read" }
    }
  }
  try await serving(scene) { coordinator in
    for arguments in [["metrics"], ["metrics", "--json"]] {
      let refused = await scene.run(arguments, at: coordinator)
      #expect(refused.status == 1, "\(arguments)")
      #expect(refused.output.isEmpty)
      #expect(refused.error == "cerebryte: refused: permission_not_granted (HTTP 403)\n")
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func metricsWithoutACoordinatorOrAnEnrollmentCarriesNothingOut() async throws {
  let scene = try await CommandScene()
  let unreachable = await scene.run(["metrics"], at: "http://127.0.0.1:1")
  #expect(unreachable.status == 3)
  #expect(unreachable.output.isEmpty)
  let empty = try TemporaryDirectory()
  let notEnrolled = await scene.run(["metrics", "--state-directory", empty.path], at: "http://127.0.0.1:1")
  #expect(notEnrolled.status == 4)
  #expect(notEnrolled.error.hasPrefix("cerebryte: not_enrolled: "))
}

/// `--node` prints the node's newest report, as the coordinator served it, as its series; `--verify` checks the
/// node's signature first, against the client's roster. Without it, the client says it did not check.
@Test(.timeLimit(.minutes(1)))
func metricsForANodePrintsItsReportVerifiedOrNot() async throws {
  let scene = try await CommandScene()
  try await scene.queue.reportNodeMetrics(
    try scene.fleet.nodeMetrics(
      sequence: 2, samples: [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)]))
  let facts = "sequence 2, started_at \(isoTime(Fleet.start))"
  try await serving(scene) { coordinator in
    let verified = await scene.run(["metrics", "--node", Fleet.mac, "--verify"], at: coordinator)
    #expect(verified.status == 0, "\(verified.error)")
    #expect(
      verified.error
        == "cerebryte: report_verified: node mac-1 signed at \(isoTime(Fleet.start)) (0 s ago), \(facts)\n")
    let lines = verified.output.split(separator: "\n").map(String.init)
    #expect(lines.contains("# TYPE cerebryte_worker_attempts_running gauge"))
    #expect(lines.contains(#"cerebryte_worker_attempts_running{node="mac-1"} 1"#))

    let unchecked = await scene.run(["metrics", "--node", Fleet.mac], at: coordinator)
    #expect(unchecked.status == 0)
    #expect(unchecked.output == verified.output)
    #expect(
      unchecked.error
        == "cerebryte: report_not_verified: node mac-1's report as the coordinator holds it: signed at "
        + "\(isoTime(Fleet.start)) (0 s ago), \(facts); --verify checks the node's own signature\n")

    let json = await scene.run(["metrics", "--node", Fleet.mac, "--verify", "--json"], at: coordinator)
    #expect(json.status == 0, "\(json.error)")
    #expect(json.error == verified.error)
    let object = try json.json
    #expect(object["node_id"] as? String == Fleet.mac)
    #expect(object["sequence"] as? Int == 2)
    #expect(object["started_at"] as? Int == Int(Fleet.start))
    #expect(object["verified"] as? Bool == true)
    let families = try #require(object["families"] as? [[String: Any]])
    #expect(families.map { $0["name"] as? String } == ["cerebryte_worker_attempts_running"])
  }
}

/// A report signed longer ago than `--max-age-seconds`, 180 by default as the coordinator's stale bound, is shown
/// with a warning: the node may have stopped reporting, or the coordinator may serve an older report than it holds.
@Test(.timeLimit(.minutes(1)))
func metricsForANodeWarnsOfAnOldReport() async throws {
  let scene = try await CommandScene()
  try await scene.queue.reportNodeMetrics(
    try scene.fleet.nodeMetrics(
      sequence: 2, samples: [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)]))
  try await serving(scene) { coordinator in
    let advance = { (seconds: TimeInterval) in
      scene.clock.advance(by: seconds)
      scene.coordinatorClock.advance(by: seconds)
    }
    advance(180)
    let fresh = await scene.run(["metrics", "--node", Fleet.mac, "--verify"], at: coordinator)
    #expect(fresh.status == 0, "\(fresh.error)")
    #expect(fresh.error.contains("(180 s ago)"))
    #expect(!fresh.error.contains("report_old"))

    advance(1)
    for arguments in [["--verify"], ["--json"], []] {
      let old = await scene.run(["metrics", "--node", Fleet.mac] + arguments, at: coordinator)
      #expect(old.status == 0, "\(old.error)")
      let warnings = old.error.split(separator: "\n").map(String.init)
      #expect(warnings.count == 2)
      #expect(warnings.first?.contains("(181 s ago)") == true)
      #expect(
        warnings.last
          == "cerebryte: report_old: node mac-1's report was signed 181 s ago, more than 180 s; the node may have "
          + "stopped reporting, or the coordinator may be serving an older report")
    }
    let allowed = await scene.run(
      ["metrics", "--node", Fleet.mac, "--verify", "--max-age-seconds", "300"], at: coordinator)
    #expect(allowed.status == 0, "\(allowed.error)")
    #expect(!allowed.error.contains("report_old"))
  }
}

/// `--max-age-seconds` is for `--node`, and from 60 to 3 600.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ["metrics", "--max-age-seconds", "300"], ["metrics", "--node", Fleet.mac, "--max-age-seconds", "59"],
    ["metrics", "--node", Fleet.mac, "--max-age-seconds", "3601"],
  ])
func aMaxAgeOutsideItsUseIsAUsageError(arguments: [String]) async throws {
  let scene = try await CommandScene()
  let usage = await scene.run(arguments, at: "http://127.0.0.1:1")
  #expect(usage.status == 2)
  #expect(usage.output.isEmpty)
}

private func isoTime(_ seconds: Int64) -> String {
  Date(timeIntervalSince1970: TimeInterval(seconds)).ISO8601Format()
}

/// A node with no report held is refused by the coordinator; `--verify` without `--node` is a usage error.
@Test(.timeLimit(.minutes(1)))
func metricsForANodeWithoutAReportIsRefused() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let none = await scene.run(["metrics", "--node", Fleet.otherMac, "--verify"], at: coordinator)
    #expect(none.status == 1)
    #expect(none.output.isEmpty)
    #expect(none.error == "cerebryte: refused: not_found (HTTP 404)\n")
  }
  let usage = await scene.run(["metrics", "--verify"], at: "http://127.0.0.1:1")
  #expect(usage.status == 2)
  #expect(usage.output.isEmpty)
}

// MARK: Refusals and failures

@Test(.timeLimit(.minutes(1)))
func aSuspendedClientIsRefusedUntilItIsActiveAgain() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    #expect(await scene.run(["jobs"], at: coordinator).status == 0)
    try await scene.set(CommandScene.client, to: .suspended)
    let refused = await scene.run(["jobs"], at: coordinator)
    #expect(refused.status == 1)
    #expect(refused.output.isEmpty)
    #expect(refused.error.hasPrefix("cerebryte: refused: "))
    try await scene.set(CommandScene.client, to: .active)
    #expect(await scene.run(["jobs"], at: coordinator).status == 0)
  }
}

/// The client holds no presence key: a request its grant allows only with a touch is refused before it is signed.
@Test(.timeLimit(.minutes(1)))
func aRequestThatNeedsATouchIsRefusedLocally() async throws {
  let scene = try await CommandScene()
  try await scene.publish { document in
    document.roles.append(
      RosterRole(
        name: "touch-submit", builtin: false,
        grants: [
          Grant(permission: "jobs.submit", scope: GrantScope(), condition: .device),
          Grant(permission: "jobs.status.read", scope: GrantScope(own: true), condition: .none),
          Grant(permission: "roster.read", scope: GrantScope(), condition: .none),
        ]))
    for index in document.identities.indices where document.identities[index].id == CommandScene.client {
      document.identities[index].bindings = [RoleBinding(role: "touch-submit", scope: nil, expires: nil)]
    }
  }
  try await serving(scene) { coordinator in
    let refused = await scene.run(["submit"], at: coordinator)
    #expect(refused.status == 1)
    #expect(refused.error == "cerebryte: refused: presence_required\n")
    let page = try await scene.queue.jobs(
      for: CommandScene.client, state: nil, band: nil, limit: 10, cursor: nil)
    #expect(page.jobs.isEmpty)
  }
}

@Test(.timeLimit(.minutes(1)))
func aCoordinatorThatDoesNotAnswerIsUnreachableAndNothingIsCarriedOut() async throws {
  let scene = try await CommandScene()
  let ran = await scene.run(["jobs"], at: "http://127.0.0.1:1")
  #expect(ran.status == 3)
  #expect(ran.output.isEmpty)
  #expect(
    ran.error
      == "cerebryte: coordinator_unreachable: no answer from http://127.0.0.1:1; nothing was carried out\n")
}

/// A state directory another command holds is busy, not broken: the message says so and names it.
@Test(.timeLimit(.minutes(1)), .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/sqlite3")))
func aStateDirectoryAnotherCommandHoldsIsBusy() async throws {
  let scene = try await CommandScene()
  // Another process holds an exclusive transaction open until its input closes.
  let holder = Process()
  let input = Pipe()
  let output = Pipe()
  holder.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
  holder.arguments = [scene.state.file("client.sqlite")]
  holder.standardInput = input
  holder.standardOutput = output
  try holder.run()
  defer {
    try? input.fileHandleForWriting.close()
    holder.waitUntilExit()
  }
  input.fileHandleForWriting.write(Data("BEGIN EXCLUSIVE;\nSELECT 'held';\n".utf8))
  #expect(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self) == "held\n")
  // The scene waits on a held lock for a short time: every open in this process waits behind a wait for a lock, so
  // the 5 s a command waits would hold up the other tests.
  let busy = await scene.run(["jobs"], at: "http://127.0.0.1:1")
  #expect(busy.status == 4)
  #expect(
    busy.error
      == "cerebryte: state_directory_busy: \(scene.state.path): another cerebryte command is using it; run this "
      + "one again once it ends\n")
}

/// Carries every call to the coordinator, but loses the answer to some frames once the coordinator took them.
private final class LosingCarrier: SessionCarrier, EnrollmentTransport {
  private let inner: APICarrier<Client>
  private let losing: Set<Int>
  private let refusing: Set<Int>
  private let exchanges = Mutex(0)

  /// - Parameters:
  ///   - losing: the exchanges whose answers are lost, counted from 1.
  ///   - refusing: the exchanges whose connection is refused, so nothing of them is sent, counted from 1.
  init(_ address: CoordinatorAddress, losingExchange losing: Int..., refusingExchange refusing: [Int] = []) {
    inner = APICarrier(address: address, logger: Logger(label: "test"))
    self.losing = Set(losing)
    self.refusing = Set(refusing)
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await inner.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await inner.responder() }
  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { try await inner.open(hello) }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    let number = exchanges.withLock { count in
      count += 1
      return count
    }
    if refusing.contains(number) { throw RequestNotSent() }
    let answer = try await inner.exchange(frame)
    if losing.contains(number) { throw URLError(.networkConnectionLost) }
    return answer
  }

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { await inner.send(call) }
}

/// Carries every call to the coordinator, but sends a copy of one frame ahead of the frame itself, as someone on the
/// path who saw the frame could, and drops the copy's answer. Counts the hellos it carries.
private final class ReplayingCarrier: SessionCarrier, EnrollmentTransport {
  final class Hellos: Sendable {
    private let count = Mutex(0)

    var sent: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
  }

  private let inner: APICarrier<Client>
  private let copied: Int
  private let hellos: Hellos
  private let exchanges = Mutex(0)

  /// - Parameter copied: the exchange whose frame is sent twice, counted from 1.
  init(_ address: CoordinatorAddress, copyingExchange copied: Int, hellos: Hellos) {
    inner = APICarrier(address: address, logger: Logger(label: "test"))
    self.copied = copied
    self.hellos = hellos
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await inner.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await inner.responder() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> {
    hellos.add()
    return try await inner.open(hello)
  }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    let number = exchanges.withLock { count in
      count += 1
      return count
    }
    if number == copied { _ = try await inner.exchange(frame) }
    return try await inner.exchange(frame)
  }

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { await inner.send(call) }
}

/// A copy of the submission's frame that reached the coordinator first was carried out, and the command's own frame
/// is refused. The command sends the same signed bytes once more in a new session, which the coordinator answers with
/// the job the copy queued: the job is submitted once, and the command says so.
@Test(.timeLimit(.minutes(1)))
func aSubmissionWhoseCopyRanFirstIsAnsweredWithItsJob() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    // The finish, the directory request, then the submission.
    let hellos = ReplayingCarrier.Hellos()
    let ran = await scene.run(
      ["submit"], at: coordinator,
      carrier: { address, _ in ReplayingCarrier(address, copyingExchange: 3, hellos: hellos) })
    #expect(ran.status == 0, "\(ran.error)")
    #expect(hellos.sent == 2)
    let id = try jobID(in: ran.output)
    let listed = await scene.run(["jobs"], at: coordinator)
    #expect(listed.output.split(separator: "\n").count == 1)
    #expect(listed.output.hasPrefix("\(id) "))
  }
}

/// A read sent again after a copy of its frame ran first runs twice, which changes nothing, and is answered.
@Test(.timeLimit(.minutes(1)))
func aReadWhoseCopyRanFirstIsAnswered() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    // The finish, then the read.
    let hellos = ReplayingCarrier.Hellos()
    let read = await scene.run(
      ["jobs"], at: coordinator,
      carrier: { address, _ in ReplayingCarrier(address, copyingExchange: 2, hellos: hellos) })
    #expect(read.status == 0, "\(read.error)")
    #expect(read.output.hasPrefix("\(id) "))
    #expect(hellos.sent == 2)
  }
}

/// The signed directory read is answered `replayed` when sent again after a copy of its frame ran first. The first
/// answer never came back, so the command says the outcome is unknown, not that the coordinator refused.
@Test(.timeLimit(.minutes(1)))
func aDirectoryReadSentAgainAndRefusedAsAReplayIsAnUnknownOutcome() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    // The finish, then the directory request.
    let hellos = ReplayingCarrier.Hellos()
    let ran = await scene.run(
      ["submit"], at: coordinator,
      carrier: { address, _ in ReplayingCarrier(address, copyingExchange: 2, hellos: hellos) })
    #expect(ran.status == 5)
    #expect(ran.output.isEmpty)
    #expect(hellos.sent == 2)
    #expect(
      ran.error
        == "cerebryte: outcome_unknown (replayed): the answer was lost; a read changes nothing, so ask again\n"
    )
    #expect(await scene.run(["jobs"], at: coordinator).output == "no jobs\n")
  }
}

/// A cancel whose copy reached the coordinator first, and which is refused `roster_changed` when sent again in a new
/// session, was recorded nowhere: the command sends the same bytes once more, as for any `roster_changed`, and the
/// cancel is carried out.
@Test(.timeLimit(.minutes(1)))
func aCancelSentAgainAndRefusedForARosterChangeIsSentOnceMore() async throws {
  let scene = try await CommandScene()
  let changes = RosterChanges(refusing: 2)
  try await serving(scene, making: .refusesCancelsAsRosterChanged(changes)) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    // The finish, then the cancel.
    let hellos = ReplayingCarrier.Hellos()
    let canceled = await scene.run(
      ["cancel", id], at: coordinator,
      carrier: { address, _ in ReplayingCarrier(address, copyingExchange: 2, hellos: hellos) })
    #expect(canceled.status == 0, "\(canceled.error)")
    #expect(changes.received == 3)
    #expect(hellos.sent == 2)
    #expect(await scene.run(["status", id], at: coordinator).output.contains("state: canceled"))
  }
}

/// A submission whose answer was lost may have been carried out: the command says so, apart from both success and
/// a coordinator never reached.
@Test(.timeLimit(.minutes(1)))
func aLostAnswerIsAnUnknownOutcome() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    // The finish, the directory request, then the submission.
    let ran = await scene.run(
      ["submit"], at: coordinator, carrier: { address, _ in LosingCarrier(address, losingExchange: 3) })
    #expect(ran.status == 5)
    #expect(ran.output.isEmpty)
    let listed = await scene.run(["jobs"], at: coordinator)
    #expect(listed.output.split(separator: "\n").count == 1)
    let id = try #require(listed.output.split(separator: " ").first.map(String.init))
    #expect(
      ran.error
        == "cerebryte: outcome_unknown (coordinator_unreachable): no answer came back, so the request may have "
        + "run; job \(id) may have been submitted: check with `cerebryte status \(id)`\n")
  }
}

/// A submission whose connection was refused never left: the command says it was not submitted, apart from a lost
/// answer, and a later submission may be tried again.
@Test(.timeLimit(.minutes(1)))
func aRefusedConnectionMeansTheJobWasNotSubmitted() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    // The finish, the directory request, then the submission.
    let ran = await scene.run(
      ["submit"], at: coordinator, carrier: { address, _ in LosingCarrier(address, refusingExchange: [3]) })
    #expect(ran.status == 3)
    #expect(ran.output.isEmpty)
    #expect(ran.error.hasPrefix("cerebryte: coordinator_unreachable: no answer from "), "\(ran.error)")
    #expect(ran.error.contains("; job "), "\(ran.error)")
    #expect(ran.error.hasSuffix(" was not submitted\n"), "\(ran.error)")
    #expect(await scene.run(["jobs"], at: coordinator).output == "no jobs\n")
  }
}

/// A read whose answer was lost changed nothing: the command says so, and that asking again is safe.
@Test(.timeLimit(.minutes(1)))
func aLostReadChangedNothing() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    // The finish, then the read.
    for arguments in [["status", id], ["jobs"], ["policy"], ["metrics"], ["metrics", "--json"]] {
      let ran = await scene.run(
        arguments, at: coordinator, carrier: { address, _ in LosingCarrier(address, losingExchange: 2) })
      #expect(ran.status == 5, "\(arguments)")
      #expect(ran.output.isEmpty, "\(arguments)")
      #expect(
        ran.error
          == "cerebryte: outcome_unknown (coordinator_unreachable): the answer was lost; a read changes nothing, "
          + "so ask again\n", "\(arguments)")
    }
  }
}

/// The client computed the job id itself, so a failure once the job was submitted names it, and says so.
@Test(.timeLimit(.minutes(1)))
func aFailedWaitNamesTheJobSubmitted() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    // The one poll lost, with no retry: the job was submitted all the same.
    let waited = await scene.run(
      ["submit", "--wait", "--poll-retries", "0"], at: coordinator,
      carrier: { address, _ in LosingCarrier(address, losingExchange: 4) })
    #expect(waited.status == 5)
    let submitted = try jobID(inFailure: waited.error)
    #expect(waited.output.contains("job_id: \(submitted)"))
    #expect(waited.error.contains("job \(submitted) was submitted"))
  }
}

/// A poll whose answer is lost is asked again, up to --poll-retries times, in a new session; the job is never
/// signed or sent again.
@Test(.timeLimit(.minutes(1)))
func submitWaitAsksAgainWhenAPollIsLost() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    async let worked: Void = {
      while (try? await scene.work()) == nil { try await Task.sleep(for: .milliseconds(20)) }
    }()
    // The finish, the directory request, the submission, then two polls lost in a row.
    let waited = await scene.run(
      ["submit", "--wait", "--poll-retries", "2"], at: coordinator,
      carrier: { address, _ in LosingCarrier(address, losingExchange: 4, 6) })
    try await worked
    #expect(waited.status == 0, "\(waited.error)")
    #expect(waited.output.contains("result: verified, signed by mac-1"))
    #expect(await scene.run(["jobs"], at: coordinator).output.split(separator: "\n").count == 1)
  }
  for retries in ["-1", "11"] {
    #expect(await scene.run(["submit", "--wait", "--poll-retries", retries], at: nil).status == 2)
  }
}

/// --wait goes on through the last second the job could still run, the bound pruning keeps its record to. Past it,
/// the job is read once more: one that ended is shown, and one that has not, with no attempt running, ends the wait.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(false, true), (true, false), (true, true)] as [(Bool, Bool)])
func submitWaitEndsOnceTheJobCouldNoLongerBeRunning(pastTheBound: Bool, expired: Bool) async throws {
  let scene = try await CommandScene()
  // Signed now, so it expires a job lifetime on; then 480 s, the 60 s maximum runtime and the 300 s margin.
  let toTheBound = defaultWaitBound + (pastTheBound ? 1 : 0)
  try await serving(scene) { coordinator in
    let waited = await scene.run(
      ["submit", "--wait", "--max-runtime-seconds", "60"], at: coordinator,
      sleeper: HookedSleeper([
        1: {
          // Both clocks move, so the coordinator takes the client's next session hello.
          advance(scene, to: toTheBound)
          if expired { try await scene.queue.sweep() }
        }
      ]))
    #expect(try recordedLastRunningSeconds(in: scene) == [defaultWaitBound])
    if expired {
      #expect(waited.status == 0, "\(waited.error)")
      #expect(waited.output.contains("state: expired"))
    } else {
      #expect(waited.status == 5)
      let id = try jobID(inFailure: waited.error)
      let ended = "wait_ended: job \(id) was submitted, but had not ended by \(Text.time(defaultWaitBound))"
      #expect(waited.error.contains(ended))
    }
  }
}

/// A bound past the end of the integers is never, so --wait has no deadline to reach.
@Test(.timeLimit(.minutes(1)))
func aWaitWhoseBoundOverflowsHasNoDeadline() throws {
  let fleet = try Fleet()
  let late = try fleet.unsealedJobSpec(expiringAt: Int64.max - 100)
  let longest = try fleet.unsealedJobSpec(expiringAt: Fleet.start, maxRuntimeSeconds: Int64.max - 100)
  #expect(Submit.waitDeadline(of: late) == Int64.max)
  #expect(Submit.waitDeadline(of: longest) == Int64.max)
}

/// The bound of a job submitted now with a 60 s maximum runtime, under the default runtime grace.
private let defaultWaitBound = Fleet.start + Int64(JobRequests.jobLifetime) + 480 + 60 + 300

/// A poll interval that passes at once, running the hook for that pause, counted from 1: what happens between one
/// poll and the next, however many frames the session took to carry them.
private final class HookedSleeper: Clock {
  typealias Instant = ContinuousClock.Instant

  private let hooks: [Int: @Sendable () async throws -> Void]
  private let pauses = Mutex(0)

  init(_ hooks: [Int: @Sendable () async throws -> Void]) { self.hooks = hooks }

  var now: Instant { ContinuousClock.now }
  var minimumResolution: Duration { .zero }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    let number = pauses.withLock { count in
      count += 1
      return count
    }
    try await hooks[number]?()
  }
}

/// Moves both clocks on to `time`.
private func advance(_ scene: CommandScene, to time: Int64) {
  let step = TimeInterval(time - scene.clock.unixSeconds)
  scene.clock.advance(by: step)
  scene.coordinatorClock.advance(by: step)
}

/// Tunes the coordinator's runtime grace to `seconds`, under the roster of a ``tunableScene()``, in place of the
/// tuning `previous`, and answers the new one's content hash.
@discardableResult
private func tuneRuntimeGrace(
  _ scene: CommandScene, to seconds: Int64, replacing previous: Data? = nil
) async throws -> Data {
  var settings = SchedulingSettings()
  settings.runtimeGraceSeconds = seconds
  let tuning = try scene.fleet.tuning(settings, previous: previous, rosterVersion: 4)
  _ = try await scene.queue.tune(tuning)
  return try SignedObject(parsing: tuning).contentHash
}

/// A scene whose roster lets the runtime grace be tuned.
private func tunableScene() async throws -> CommandScene {
  let scene = try await CommandScene()
  try await scene.publish { $0.scheduling = Fleet.schedulingBounds }
  return scene
}

/// A worker that starts the job 10 s before its spec expires, heartbeats it running and never reports.
private final class StalledWorker: Sendable {
  static let started = Fleet.start + Int64(JobRequests.jobLifetime) - 10

  private let scene: CommandScene
  private let running = Mutex<[AttemptReference]>([])

  init(_ scene: CommandScene) { self.scene = scene }

  func start() async throws {
    advance(scene, to: Self.started)
    let offer = try await scene.start()
    running.withLock { $0 = [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)] }
  }

  /// Moves on to `time`, the worker heartbeating as it does, and sweeps.
  func elapse(to time: Int64) async throws {
    advance(scene, to: time)
    _ = try await scene.queue.heartbeat(try scene.fleet.heartbeat(running: running.withLock { $0 }))
    try await scene.queue.sweep()
  }
}

/// The `submit` of a job that runs at most 60 s and is not run again.
private let stalledSubmission = [
  "submit", "--wait", "--max-runtime-seconds", "60", "--retry-safety", "side_effects",
]

/// With the coordinator's grace above the default, --wait goes on past the default's bound, to the time the running
/// attempt says it settles by, and past that one too when a grace raised meanwhile moves it. `settles_by` is in the
/// coordinator's time: a client whose clock is `ahead` of it waits that much longer by its own.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(false, 0), (true, 0), (false, 100)] as [(Bool, TimeInterval)])
func submitWaitWaitsThroughTheSettlementOfAStalledJob(raised: Bool, ahead: TimeInterval) async throws {
  let scene = try await tunableScene()
  let first = try await tuneRuntimeGrace(scene, to: 900)
  let worker = StalledWorker(scene)
  // The first second past the runtime and the grace, at which a sweep settles the job, by the coordinator's clock.
  let settled = StalledWorker.started + 60 + (raised ? 1_800 : 900) + 1
  let atTheFirstBound = StalledWorker.started + 60 + 900 + 1
  try await serving(scene) { coordinator in
    let waited = await scene.run(
      stalledSubmission, at: coordinator,
      sleeper: HookedSleeper([
        1: {
          try await worker.start()
          try await worker.elapse(to: defaultWaitBound + 1)
        },
        // Still running: past the first `settles_by` when the grace was raised, and short of it otherwise, though
        // a clock 100 s ahead then reads past it.
        2: {
          if raised { try await tuneRuntimeGrace(scene, to: 1_800, replacing: first) }
          try await worker.elapse(to: raised ? atTheFirstBound + 10 : settled - 50)
        },
        3: { try await worker.elapse(to: settled) },
      ]),
      clock: AheadClock(scene.clock, by: ahead))
    #expect(settled > defaultWaitBound + 1)
    #expect(waited.status == 0, "\(waited.error)")
    #expect(waited.output.contains("state: outcome_unknown (runtime_exceeded)"), "\(waited.output)")
    // Nothing but the warning of the clock offset, if the clocks are apart.
    #expect(waited.error.split(separator: "\n").allSatisfy { $0.hasPrefix("cerebryte: clock_offset: ") })
    #expect(waited.error.isEmpty == (ahead == 0))
  }
}

/// A `settles_by` further off than any grace could put it is ignored: the wait ends at the bound it held.
@Test(.timeLimit(.minutes(1)))
func submitWaitIgnoresASettlesByNoGraceCouldGive() async throws {
  let scene = try await CommandScene()
  let worker = StalledWorker(scene)
  try await serving(scene) { coordinator in
    let waited = await scene.run(
      stalledSubmission, at: coordinator,
      sleeper: HookedSleeper([
        1: {
          try await worker.start()
          try scene.coordinatorDatabase.withConnection {
            try $0.run("UPDATE attempts SET refused_seconds = 1000000")
          }
          try await worker.elapse(to: defaultWaitBound + 1)
        }
      ]))
    #expect(waited.status == 5)
    #expect(waited.error.contains("had not ended by \(Text.time(defaultWaitBound))"), "\(waited.error)")
  }
}

/// A job that cannot be read once past the bound ends the wait as one still running does.
@Test(.timeLimit(.minutes(1)))
func submitWaitGivesUpWhenTheJobCannotBeReadPastItsBound() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let waited = await scene.run(
      ["submit", "--wait"], at: coordinator,
      sleeper: HookedSleeper([
        1: {
          advance(scene, to: defaultWaitBound + 1)
          try await scene.set(CommandScene.client, to: .suspended)
        }
      ]))
    #expect(waited.status == 5)
    #expect(waited.error.contains("wait_ended"), "\(waited.error)")
  }
}

/// A maximum runtime near the end of the integers is refused before anything is signed, waited for or not.
@Test(.timeLimit(.minutes(1)))
func submitWaitRefusesAMaximumRuntimeNearTheEndOfTheIntegers() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let refused = await scene.run(
      ["submit", "--wait", "--max-runtime-seconds", String(Int64.max)], at: coordinator)
    #expect(refused.status == 2, "\(refused.error)")
    #expect(refused.error.contains("integer out of range"))
    let recorded = try recordedJobIDs(in: scene)
    #expect(recorded.isEmpty)
  }
}

/// With --json, standard output is the API's JSON alone, and what the client knows of the submission, its job id
/// first, is a JSON line on standard error, written before any wait.
@Test(.timeLimit(.minutes(1)))
func submitWithJSONWritesTheSubmissionToStandardErrorBeforeWaiting() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let lost = await scene.run(
      ["submit", "--wait", "--json", "--poll-retries", "0"], at: coordinator,
      carrier: { address, _ in LosingCarrier(address, losingExchange: 4) })
    #expect(lost.status == 5)
    #expect(lost.output.isEmpty)
    let first = try #require(lost.error.split(separator: "\n").first)
    let submission = try #require(try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
    let id = try #require(submission["job_id"] as? String)
    #expect(submission["submitted"] as? Bool == true)
    #expect(submission["sealed_to"] as? [String] == [Fleet.mac])
    let leftOut = try #require(submission["left_out"] as? [[String: String]])
    #expect(leftOut.contains(["node": Fleet.otherMac, "reason": "no_valid_prekey"]))
    #expect((submission["prekey_refused"] as? [Any])?.isEmpty == true)
    #expect(lost.error.contains("job \(id) was submitted"))
    // The job submitted first is the one the worker would take first.
    try await scene.work()

    async let worked: Void = {
      while (try? await scene.work()) == nil { try await Task.sleep(for: .milliseconds(20)) }
    }()
    let waited = await scene.run(["submit", "--wait", "--json"], at: coordinator)
    try await worked
    #expect(waited.status == 0, "\(waited.error)")
    #expect(try waited.json["state"] as? String == "succeeded")
    let lines = try waited.errorJSON
    #expect(lines.count == 2)
    let finalID = try waited.json["job_id"] as? String
    #expect(lines.first?["job_id"] as? String == finalID)
    #expect((lines.last?["result"] as? [String: Any])?["verdict"] as? String == "verified")
  }
}

/// A coordinator named by a name, or reached over `https`, is refused before anything is sent.
@Test(.timeLimit(.minutes(1)))
func aCoordinatorNotNamedByAnAddressLiteralIsNotReached() async throws {
  let scene = try await CommandScene()
  let reached = Mutex(false)
  for address in [
    "http://localhost:23732", "http://coordinator.example:23732", "https://127.0.0.1:23732",
    "https://192.0.2.1:23732", "http://user@192.0.2.1:23732",
  ] {
    let ran = await scene.run(
      ["jobs", "--coordinator", address], at: nil,
      carrier: { address, logger in
        reached.withLock { $0 = true }
        return APICarrier(address: address, logger: logger)
      })
    #expect(ran.status == 2, "\(address)")
    #expect(ran.output.isEmpty)
  }
  #expect(!reached.withLock { $0 })
}

/// A coordinator beyond this Mac is reached at the address it is named by. The carrier here sends to a closed
/// loopback port instead, so nothing leaves this Mac.
@Test(.timeLimit(.minutes(1)))
func aCoordinatorBeyondThisMacIsReachedAtItsAddress() async throws {
  let scene = try await CommandScene()
  let reached = Mutex<[String]>([])
  let closed = try CoordinatorAddress("http://127.0.0.1:1")
  let ran = await scene.run(
    ["jobs", "--coordinator", "http://192.0.2.1:23732"], at: nil,
    carrier: { address, logger in
      reached.withLock { $0.append(address.url.absoluteString) }
      return APICarrier(address: closed, logger: logger)
    })
  #expect(reached.withLock { $0 } == ["http://192.0.2.1:23732"])
  #expect(ran.status == 3)
}

/// One session per command, closed as the command ends, and nothing of it written to the state directory.
@Test(.timeLimit(.minutes(1)))
func everyCommandClosesItsSessionAndKeepsNothingOfIt() async throws {
  let scene = try await CommandScene()
  let before = try FileManager.default.contentsOfDirectory(atPath: scene.state.path).sorted()
  try await serving(scene) { coordinator in
    let id = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    for arguments in [["whoami"], ["jobs"], ["status", id], ["policy"], ["cancel", id]] {
      #expect(await scene.run(arguments, at: coordinator).status == 0)
    }
  }
  let opened = scene.log.lines("session_opened")
  let closed = scene.log.lines("session_closed")
  #expect(opened.count == 6)
  #expect(closed.count == 6)
  #expect(closed.allSatisfy { $0["reason"]?.description == "peer_closed" })
  let after = try FileManager.default.contentsOfDirectory(atPath: scene.state.path).sorted()
  #expect(after.filter { !before.contains($0) && !$0.hasPrefix(ClientDatabase.kind.name) }.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func verboseLogsTheSessionToStandardError() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let quiet = await scene.run(["jobs"], at: coordinator)
    #expect(quiet.error.isEmpty)
    let verbose = await scene.run(["jobs", "--verbose"], at: coordinator)
    #expect(verbose.status == 0)
    let lines = verbose.error.split(separator: "\n")
    #expect(lines.contains { $0.hasPrefix("info session_opened ") && $0.contains("responder=coordinator-1") })
    #expect(lines.contains { $0.hasPrefix("info session_closed ") && $0.contains("reason=closed") })
  }
}

// MARK: The state directory

@Test(.timeLimit(.minutes(1)))
func aStateDirectoryThatIsNotOwnerOnlyOrNotEnrolledIsRefused() async throws {
  let scene = try await CommandScene()
  let empty = try TemporaryDirectory()
  let notEnrolled = await scene.run(["jobs", "--state-directory", empty.path], at: "http://127.0.0.1:1")
  #expect(notEnrolled.status == 4)
  #expect(notEnrolled.error.hasPrefix("cerebryte: not_enrolled: \(empty.path) holds no enrolled identity"))
  #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
  #expect(chmod(scene.state.path, 0o750) == 0)
  let open = await scene.run(["jobs"], at: "http://127.0.0.1:1")
  #expect(open.status == 4)
  #expect(open.error.hasPrefix("cerebryte: state_directory_unusable: \(scene.state.path)"))
  #expect(await scene.run(["jobs", "--state-directory", "relative"], at: "http://127.0.0.1:1").status == 2)
}

@Test(.timeLimit(.minutes(1)))
func theStateDirectoryIsTheOptionElseTheVariableElseApplicationSupport() async throws {
  let scene = try await CommandScene()
  let other = try TemporaryDirectory()
  let otherPath = other.path
  try await serving(scene) { coordinator in
    let variable = [StateDirectory.variable: scene.state.path]
    #expect(await scene.run(["jobs"], at: coordinator, variables: variable).status == 0)
    let option = await scene.run(
      ["jobs", "--state-directory", otherPath], at: coordinator, variables: variable)
    #expect(option.status == 4)
    #expect(option.error.contains(otherPath))
    let relative = await scene.run(["jobs"], at: coordinator, variables: [StateDirectory.variable: "state"])
    #expect(relative.status == 2)
    let fallback = await scene.run(["jobs"], at: coordinator, variables: [StateDirectory.variable: ""])
    #expect(fallback.status == 4)
    #expect(fallback.error.contains("\(scene.home.path)/Library/Application Support/cerebryte"))
  }
}

// MARK: Parsing and output

@Test(.timeLimit(.minutes(1)))
func helpIsDoneAndAnythingElseUnparsedIsAUsageError() async {
  let terminal = TestTerminal()
  let environment = cerebryte.Environment(
    terminal: terminal, variables: [:], homeDirectory: "/nonexistent", wallClock: ManualClock(Fleet.start),
    sleeper: ContinuousClock(), pollInterval: .milliseconds(20),
    connect: { address, logger in APICarrier(address: address, logger: logger) })
  #expect(await Cerebryte.run(["--help"], in: environment) == 0)
  #expect(await Cerebryte.run(["help", "submit"], in: environment) == 0)
  #expect(await Cerebryte.run(["--version"], in: environment) == 0)
  #expect(terminal.error.isEmpty)
  #expect(terminal.output.contains("USAGE: cerebryte submit"))
  #expect(await Cerebryte.run([], in: environment) == 2)
  #expect(await Cerebryte.run(["logs"], in: environment) == 2)
  #expect(await Cerebryte.run(["submit", "--nope"], in: environment) == 2)
}

/// Decoders keep the first of a repeated key and jq the last, so a repeated key could show a --json reader another
/// job than the one checked. An answer repeating a key in any object, however the key is escaped, is not printed.
@Test(.timeLimit(.minutes(1)))
func anAnswerRepeatingAKeyIsNotPrinted() throws {
  let refused = [
    #"{"job_id":"a","state":"queued","job_id":"b"}"#,
    #"{"job_id":"a","job\u005fid":"b"}"#,
    #"{"jo\u0062_id":"a","job_id":"b"}"#,
    #"{"a":{"k":1,"k":2}}"#,
    #"[{"k":1},{"x":[{"k":1,"k":2}]}]"#,
    #"{"\u00e9":1,"é":2}"#,
  ]
  for json in refused {
    #expect(Text.terminalSafe(json: Data(json.utf8)) == nil, "\(json)")
  }
  let kept = [
    #"{"a":{"k":1},"b":{"k":2}}"#, #"[{"k":1},{"k":2}]"#, #"{"k":"k","v":["k","k"]}"#,
    #"{"a\"b":1,"a\\b":2,"ab":3}"#, #"{"":1,"x":{"":2}}"#,
  ]
  for json in kept {
    #expect(Text.terminalSafe(json: Data(json.utf8)) == json + "\n", "\(json)")
  }
}

@Test(.timeLimit(.minutes(1)))
func whatTheCoordinatorSaysCannotDriveTheTerminal() throws {
  let hostile = "a\u{1B}[2Jb\u{7}c\u{202E}d\n\u{E0041}e\u{2028}f\u{2029}g\u{0378}h"
  #expect(Text.printable(hostile) == "a?[2Jb?c?d??e?f?g?h")
  // Unknown keys among them, which no decoding of the schema looks at.
  let json = Data(
    #"{"reason":"x\u001b[2J","note":"\#u{202E}y\#u{E0041}","x_extra":"\#u{2028}\#u{0378}","n":[1, 2]}"#.utf8)
  let safe = try #require(Text.terminalSafe(json: json))
  #expect(!safe.unicodeScalars.contains { $0.properties.generalCategory == .format })
  #expect(!safe.unicodeScalars.contains { ["\u{2028}", "\u{0378}"].contains($0) })
  #expect(!safe.dropLast().unicodeScalars.contains { $0.properties.generalCategory == .control })
  #expect(safe.contains("[1, 2]"))
  let original = try #require(try JSONSerialization.jsonObject(with: json) as? NSDictionary)
  let reparsed = try #require(try JSONSerialization.jsonObject(with: Data(safe.utf8)) as? NSDictionary)
  #expect(original == reparsed)
  // Raw line breaks and tabs in a string are not JSON: such an answer is not printed at all.
  for raw in ["\r", "\n", "\t", "\u{1B}"] {
    #expect(Text.terminalSafe(json: Data(#"{"x_extra":"a\#(raw)b"}"#.utf8)) == nil, "\(raw.debugDescription)")
  }
  #expect(Text.terminalSafe(json: Data("not json".utf8)) == nil)
  #expect(Text.terminalSafe(json: try #require(#"{"a":"b"}"#.data(using: .utf16LittleEndian))) == nil)
}
