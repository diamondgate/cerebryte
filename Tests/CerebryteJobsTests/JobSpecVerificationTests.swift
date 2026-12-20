import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

// A worker's checks on an offered job spec (docs/spec/worker.md, "Verifying a job spec"), against its own roster.
// The coordinator holds no authority, so each test hands the worker something a hostile or mistaken coordinator
// could relay.

// MARK: - Accepted

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDiagnosticSpecWithinEveryGrantIsAdmitted() throws {
  let fleet = try Fleet()
  let spec = try fleet.spec()
  let job = try fleet.worker(try fleet.tieredRoster()).admit(spec)
  #expect(job.jobID == (try jobID(of: spec)))
  #expect(job.attempt == 1)
  #expect(job.submitter == Fleet.laptop)
  #expect(job.schedule.jobClass == DiagnosticTask.jobClass)
  #expect(job.payload.task == diagnosticTask)
  #expect(job.expiresAt == fleet.clock.unixSeconds + 3600)
  #expect(!job.isRepeat)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAgentAndAClientDeviceMaySubmit() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  for submitter in [Fleet.agent, Fleet.phone] {
    #expect(try worker.admit(try fleet.spec(by: submitter)).submitter == submitter)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aProductionRosterAdmitsTheSameSpec() throws {
  let fleet = try Fleet(trust: .production)
  #expect(try !fleet.worker(try fleet.tieredRoster()).admit(try fleet.spec()).isRepeat)
}

// MARK: - The offer

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anOfferMustNameTheSpecsContentHash() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let spec = try fleet.spec()
  let id = try jobID(of: spec)
  let mismatch = WorkerRefusal.offerMismatch("job_id is not the spec's content hash")
  expectRefusal(mismatch) {
    try worker.admit(jobID: try jobID(of: try fleet.spec()), attempt: 1, spec: spec, history: .none)
  }
  expectRefusal(mismatch) { try worker.admit(jobID: id.uppercased(), attempt: 1, spec: spec, history: .none) }
  expectRefusal(mismatch) { try worker.admit(jobID: "", attempt: 1, spec: spec, history: .none) }
  expectRefusal(.offerMismatch("attempt numbers start at 1")) {
    try worker.admit(jobID: id, attempt: 0, spec: spec, history: .none)
  }
  expectRefusal(.object(.malformed)) { try worker.admit(jobID: id, attempt: 1, spec: Data(), history: .none) }
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    (5, false, RetrySafety.idempotent, true), (4, false, .idempotent, false), (3, false, .idempotent, false),
    (5, true, .idempotent, true), (5, true, .checkpointed, true), (5, false, .sideEffects, true),
    (5, true, .sideEffects, false),
  ])
func aWorkerTakesOnlyALaterAttemptAndNeverRerunsSideEffects(
  attempt: Int64, executed: Bool, safety: RetrySafety, admitted: Bool
) {
  #expect(
    JobHistory(highestAttempt: 4, executed: executed).admits(attempt: attempt, retrySafety: safety)
      == admitted)
  #expect(JobHistory.none.admits(attempt: 1, retrySafety: safety))
}

// MARK: - Repeats (a later attempt of a spec already recorded)

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLaterAttemptOfARecordedSpecIsARepeatCheckedInFull() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let spec = try fleet.spec()
  try worker.commit(try worker.admit(spec))
  let second = try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: true))
  #expect(second.isRepeat)
  #expect(second.attempt == 2)
  // Committing a repeat records nothing and refuses nothing.
  try worker.commit(second)
  expectRefusal(.staleOffer) {
    try worker.admit(spec, attempt: 1, history: JobHistory(highestAttempt: 1, executed: false))
  }
  expectRefusal(.staleOffer) {
    try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 2, executed: false))
  }
}

/// A spec passes freshness through the whole of second expiry + 120, so until then it is a repeat, never a first
/// copy recorded again (cerebryte#21).
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [false, true])
func aSpecOfferedAgainInTheLastSecondItCanPassFreshnessIsARepeat(persistentStore: Bool) throws {
  let fleet = try Fleet()
  let replayStore: any ReplayStore =
    persistentStore ? SQLiteReplayStore(database: try inMemoryCoordinatorDatabase()) : InMemoryReplayStore()
  let worker = fleet.worker(try fleet.tieredRoster(), replayStore: replayStore)
  let spec = try fleet.spec(lifetime: 3600)
  try worker.commit(try worker.admit(spec))
  fleet.clock.advance(by: TimeInterval(3600 + SignedObjectVerifier.clockTolerance) + 0.999)
  let again = try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: false))
  #expect(again.isRepeat)
}

/// A repeat proves what its own signatures prove: a touched spec meets a `device` grant again on its next attempt.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRepeatKeepsThePresenceOfItsOwnSignatures() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(
    try fleet.tieredRoster { Fleet.condition("jobs.submit", of: "operator-submit", to: .device, in: &$0) })
  let seen = JobHistory(highestAttempt: 1, executed: false)
  let touched = try fleet.spec(touched: true)
  try worker.commit(try worker.admit(touched))
  #expect(try worker.admit(touched, attempt: 2, history: seen).isRepeat)
  expectRefusal(.submitterNotPermitted(.presenceRequired)) { try worker.admit(try fleet.spec()) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSpecWithSideEffectsThatRanHereIsNeverRunAgain() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  var schedule = diagnosticSchedule
  schedule.retrySafety = .sideEffects
  let spec = try fleet.spec(schedule: schedule)
  try worker.commit(try worker.admit(spec))
  expectRefusal(.staleOffer) {
    try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: true))
  }
  #expect(
    try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: false)).isRepeat)
}

/// A recorded spec this worker has no history of is someone else's object under the same signer and unique id, or
/// a record it lost; either way it is a replay, never a new job.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRecordedSpecWithoutHistoryIsAReplay() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let uniqueID = SignedObjectHeader.newUniqueID()
  let spec = try fleet.spec(uniqueID: uniqueID)
  try worker.commit(try worker.admit(spec))
  expectRefusal(.object(.replayed)) { try worker.admit(spec, attempt: 2) }
  var other = diagnosticSchedule
  other.maxRuntimeSeconds = 61
  let sameKey = try fleet.spec(schedule: other, uniqueID: uniqueID)
  #expect(try jobID(of: sameKey) != (try jobID(of: spec)))
  expectRefusal(.object(.replayed)) { try worker.admit(sameKey) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func mirroredAndRecombinedSignaturesAreRepeatsNeverNewJobs() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let spec = try fleet.spec(touched: true)
  let job = try worker.admit(spec)
  try worker.commit(job)
  let seen = JobHistory(highestAttempt: 1, executed: false)
  for copy in [try mirrored(spec), try recombined(spec, try mirrored(spec), slot: 1)] {
    #expect(copy != spec)
    #expect(try jobID(of: copy) == job.jobID)
    expectRefusal(.object(.replayed)) { try worker.admit(copy, attempt: 2) }
    expectRefusal(.staleOffer) { try worker.admit(copy, attempt: 1, history: seen) }
    #expect(try worker.admit(copy, attempt: 2, history: seen).isRepeat)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCopyCommittedFirstMakesTheOtherAReplay() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let spec = try fleet.spec()
  let first = try worker.admit(spec)
  let second = try worker.admit(try mirrored(spec))
  try worker.commit(first)
  expectRefusal(.object(.replayed)) { try worker.commit(second) }
}

/// A new roster between check and commit means a new verifier. That refuses nothing: the worker checks the offer
/// or cancel again under the new roster, instead of reporting a refusal that would exclude it from the job.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterSwapBetweenCheckAndCommitIsCheckedAgain() throws {
  let fleet = try Fleet()
  let store = InMemoryReplayStore()
  let before = fleet.worker(try fleet.tieredRoster(), replayStore: store)
  let after = fleet.worker(try fleet.successor(of: before.roster) { _ in }, replayStore: store)
  let spec = try fleet.spec()
  let job = try before.admit(spec)
  do {
    try after.commit(job)
    Issue.record("a job checked under the old roster was committed under the new one")
  } catch {
    #expect(error == .object(.checkedByAnotherVerifier))
    #expect(error.recovery == .checkAgain)
  }
  let again = try after.admit(spec)
  try after.commit(again)

  // A later attempt, recorded already, is bound to its verifier too: the new roster may no longer allow it.
  let narrowed = fleet.worker(
    try fleet.successor(of: after.roster) {
      Fleet.scope("jobs.submit", of: "operator-submit", to: GrantScope(jobClasses: ["build"]), in: &$0)
    }, replayStore: store)
  let seen = JobHistory(highestAttempt: 1, executed: false)
  let repeated = try after.admit(spec, attempt: 2, history: seen)
  #expect(repeated.isRepeat)
  do {
    try narrowed.commit(repeated)
    Issue.record("a repeat checked under the old roster was committed under the new one")
  } catch {
    #expect(error == .object(.checkedByAnotherVerifier))
    #expect(error.recovery == .checkAgain)
  }
  expectRefusal(.submitterNotPermitted(.outOfScope)) { try narrowed.admit(spec, attempt: 2, history: seen) }

  let target = CancelTarget(jobID: again.jobID, submitter: again.submitter, jobClass: again.schedule.jobClass)
  let cancel = try fleet.cancel(again.jobID)
  let obeyed = try before.checkCancel(cancel, for: target)
  do {
    try after.commit(obeyed)
    Issue.record("a cancel checked under the old roster was committed under the new one")
  } catch {
    #expect(error == .object(.checkedByAnotherVerifier))
    #expect(error.recovery == .checkAgain)
  }
  try after.commit(try after.checkCancel(cancel, for: target))
}

/// A repeat is committed only while it and its signer are still within their expiry, as a first copy is.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [false, true])
func aRepeatIsCommittedOnlyBeforeItOrItsSignerExpires(signerExpires: Bool) throws {
  let fleet = try Fleet()
  let worker = fleet.worker(
    try fleet.tieredRoster { document in
      for index in document.identities.indices
      where signerExpires && document.identities[index].id == Fleet.laptop {
        document.identities[index].expires = fleet.clock.unixSeconds + 600
      }
    })
  let spec = try fleet.spec(lifetime: 3600)
  try worker.commit(try worker.admit(spec))
  let repeated = try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: false))
  let lifetime = signerExpires ? 600 : 3600 + SignedObjectVerifier.clockTolerance
  fleet.clock.advance(by: TimeInterval(lifetime))
  try worker.commit(repeated)
  fleet.clock.advance(by: 1)
  expectRefusal(.object(signerExpires ? .signerExpired : .expired)) { try worker.commit(repeated) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anotherWorkerCannotCommitWhatThisOneChecked() throws {
  let fleet = try Fleet()
  let roster = try fleet.tieredRoster()
  let job = try fleet.worker(roster).admit(try fleet.spec())
  expectRefusal(.object(.checkedByAnotherVerifier)) { try fleet.worker(roster).commit(job) }
}

// MARK: - The signed object

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theSignedObjectMustPassEveryCheckAgainstTheWorkersRoster() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  expectRefusal(.object(.wrongFleet)) { try worker.admit(try fleet.spec(fleetID: Fleet.otherFleetID)) }
  expectRefusal(.object(.wrongAudience)) { try worker.admit(try fleet.spec(audience: "coordinator")) }
  expectRefusal(.object(.lifetimeTooLong)) { try worker.admit(try fleet.spec(lifetime: 86_401)) }
  #expect(try !worker.admit(try fleet.spec(lifetime: 86_400)).isRepeat)
  expectRefusal(.object(.notYetValid)) {
    try worker.admit(
      try fleet.spec(issuedAt: fleet.clock.unixSeconds + SignedObjectVerifier.clockTolerance + 1))
  }
  let expiring = try fleet.spec(lifetime: 60)
  fleet.clock.advance(by: TimeInterval(60 + SignedObjectVerifier.clockTolerance + 1))
  expectRefusal(.object(.expired)) { try worker.admit(expiring) }
  expectRefusal(.object(.developmentSignerNotAccepted)) {
    try worker.admit(
      try fleet.signByDevelopmentKey(
        .jobSpec, body: try fleet.encode(JobSpecBody(schedule: diagnosticSchedule, payload: Data("{}".utf8))))
    )
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSpecFromAnOlderEpochIsRefused() throws {
  let fleet = try Fleet()
  expectRefusal(.object(.staleEpoch)) {
    try fleet.worker(try fleet.tieredRoster(), highestEpochSeen: 2).admit(try fleet.spec())
  }
}

/// The worker logs every acceptance under a development roster (docs/spec/signed-object.md), repeats included.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [Fleet.Trust.development, .production])
func everyAcceptanceUnderADevelopmentRosterIsMarked(trust: Fleet.Trust) throws {
  let fleet = try Fleet(trust: trust)
  let worker = fleet.worker(try fleet.tieredRoster())
  let spec = try fleet.spec()
  let job = try worker.admit(spec)
  #expect(job.acceptedUnderDevelopmentKey == (trust == .development))
  try worker.commit(job)
  let repeated = try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: false))
  #expect(repeated.isRepeat)
  #expect(repeated.acceptedUnderDevelopmentKey == (trust == .development))
  var target = CancelTarget(jobID: job.jobID, submitter: job.submitter, jobClass: job.schedule.jobClass)
  let cancel = try fleet.cancel(job.jobID)
  let obeyed = try worker.checkCancel(cancel, for: target)
  #expect(obeyed.acceptedUnderDevelopmentKey == (trust == .development))
  try worker.commit(obeyed)
  target.obeyedCancel = obeyed.contentHash
  let again = try worker.checkCancel(cancel, for: target)
  #expect(again.isRedelivery)
  #expect(again.acceptedUnderDevelopmentKey == (trust == .development))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDevelopmentKeyIsRefusedUnderAProductionRoster() throws {
  let fleet = try Fleet(trust: .production)
  let body = try fleet.encode(
    JobSpecBody(schedule: diagnosticSchedule, payload: try fleet.encode(JobPayload(task: diagnosticTask))))
  expectRefusal(.object(.developmentSignerNotAccepted)) {
    try fleet.worker(try fleet.tieredRoster()).admit(try fleet.signByDevelopmentKey(.jobSpec, body: body))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [IdentityStatus.suspended, .revoked])
func aSubmitterNoLongerActiveIsRefused(status: IdentityStatus) throws {
  let fleet = try Fleet()
  let roster = try fleet.tieredRoster { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].status = status
    }
  }
  expectRefusal(.object(.signerNotActive)) { try fleet.worker(roster).admit(try fleet.spec()) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPresenceSignatureByAnotherIdentityIsRefused() throws {
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .jobSpec,
    fleetID: Fleet.fleetID,
    uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: now, expiresAt: now + 60, epoch: 1,
    rosterVersion: 1,
    signer: .rosterKey(Fleet.laptop), presenceSigner: .rosterKey(Fleet.console), audience: "workers")
  let body = try fleet.encode(
    JobSpecBody(
      schedule: diagnosticSchedule,
      payload: try fleet.encode(JobPayload(tiers: ["guarded"], task: diagnosticTask))))
  let spec = try SignedObject.sign(
    header: header, body: body,
    signers: [
      .identity(.rosterKey(Fleet.laptop), fleet.key(Fleet.laptop)),
      .presence(.rosterKey(Fleet.console), fleet.consolePresenceKey),
    ]
  ).encoded
  expectRefusal(.object(.presenceSignerMismatch)) { try fleet.worker(try fleet.tieredRoster()).admit(spec) }
}

/// The worker waits for the newer roster, or for its store, instead of refusing: a refusal would exclude it from
/// the job for good.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNewerRosterOrABrokenReplayStoreRefusesNothing() throws {
  let fleet = try Fleet()
  let roster = try fleet.tieredRoster()
  do {
    _ = try fleet.worker(roster).admit(try fleet.spec(rosterVersion: 3))
    Issue.record("a spec under a newer roster was admitted")
  } catch let refusal as WorkerRefusal {
    #expect(refusal == .object(.rosterStale))
    #expect(refusal.recovery == .fetchRoster)
  }
  do {
    _ = try fleet.worker(roster, replayStore: BrokenReplayStore()).admit(try fleet.spec())
    Issue.record("a spec was admitted without a replay store")
  } catch let refusal as WorkerRefusal {
    #expect(refusal == .object(.replayStoreUnavailable))
    #expect(refusal.recovery == .retryStore)
  }
  #expect(WorkerRefusal.object(.expired).recovery == nil)
  #expect(WorkerRefusal.object(.replayed).recovery == nil)
  #expect(WorkerRefusal.staleOffer.recovery == nil)
  #expect(WorkerRefusal.submitterNotPermitted(.outOfScope).recovery == nil)
}

// MARK: - Who signed it

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [Fleet.mac, Fleet.console])
func onlySubmitterKindsMaySignASpec(signer: String) throws {
  let fleet = try Fleet()
  expectRefusal(.wrongIdentityKind) {
    try fleet.worker(try fleet.tieredRoster()).admit(try fleet.spec(by: signer))
  }
}

// MARK: - The body

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theBodyIsHeldToTheCoordinatorsRules() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  expectRefusal(.body(.malformedBody)) {
    try worker.admit(try fleet.sign(.jobSpec, body: Data("not json".utf8), by: Fleet.laptop))
  }
  let valid = try fleet.encode(JobSpecBody(schedule: diagnosticSchedule, payload: Data()))
  expectRefusal(.body(.unknownField)) {
    try worker.admit(
      try fleet.sign(.jobSpec, body: Data(#"{"extra": 1, "#.utf8) + valid.dropFirst(), by: Fleet.laptop))
  }
  var empty = diagnosticSchedule
  empty.resources.memoryBytes = 0
  expectRefusal(.invalidBody(.invalidBody("memory_bytes must be positive"))) {
    try worker.admit(try fleet.spec(schedule: empty))
  }
  var urgent = diagnosticSchedule
  urgent.band = .urgent
  expectRefusal(.invalidBody(.bandNotAllowed)) { try worker.admit(try fleet.spec(schedule: urgent)) }
  expectRefusal(.invalidPayload(InvalidPayload(detail: "tiers must be tokens without *"))) {
    try worker.admit(try fleet.spec(payload: JobPayload(tiers: ["gu*"], task: diagnosticTask)))
  }
  #expect(WorkerRefusal.invalidPayload(InvalidPayload(detail: "x")).reason == "invalid_payload")
  #expect(WorkerRefusal.invalidBody(.bandNotAllowed).reason == "band_not_allowed")
}

// MARK: - The node's own grant

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aJobOutsideTheNodesOwnGrantIsRefusedBeforeTheSubmittersIsChecked() throws
{
  let fleet = try Fleet()
  let roster = try fleet.tieredRoster { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].bindings = [
        RoleBinding(role: "worker", scope: GrantScope(jobClasses: ["build"]), expires: nil)
      ]
    }
    // The submitter's grant would refuse too, for its own reason.
    Fleet.scope("jobs.submit", of: "operator-submit", to: GrantScope(jobClasses: ["build"]), in: &document)
  }
  expectRefusal(.nodeNotPermitted(.outOfScope)) { try fleet.worker(roster).admit(try fleet.spec()) }
  // A node outside the roster is never sealed to, so its check stops at the payload.
  expectRefusal(.sealedPayload(.box(.notARecipient))) {
    try fleet.worker(roster, node: "stranger").admit(try fleet.spec())
  }
}

/// The reason is the evaluator's either way; the detail tells an operator whose grant refused.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aGrantRefusalNamesThePermissionThatRefused() {
  #expect(WorkerRefusal.nodeNotPermitted(.outOfScope).reason == "out_of_scope")
  #expect(WorkerRefusal.nodeNotPermitted(.outOfScope).detail == "node.jobs.run")
  #expect(WorkerRefusal.submitterNotPermitted(.outOfScope).reason == "out_of_scope")
  #expect(WorkerRefusal.submitterNotPermitted(.outOfScope).detail == "jobs.submit")
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyRequestedLabelMustBeOneOfTheNodesRosterLabels() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  var schedule = diagnosticSchedule
  schedule.nodeLabels = ["macos", "linux"]
  expectRefusal(.labelsNotMatched) { try worker.admit(try fleet.spec(schedule: schedule)) }
  schedule.nodeLabels = ["macos", "apple-silicon"]
  #expect(
    try worker.admit(try fleet.spec(schedule: schedule)).schedule.nodeLabels == ["apple-silicon", "macos"])
}

// MARK: - The submitter's grant

@Test(.timeLimit(.minutes(1)), .diagRecorded) func tierCeremoniesAreEnforcedOnTheSubmitter() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  func spec(_ tiers: [String], touched: Bool = true) throws -> Data {
    try fleet.spec(payload: JobPayload(tiers: tiers, task: diagnosticTask), touched: touched)
  }
  expectRefusal(.submitterNotPermitted(.templateRequired)) { try worker.admit(try spec(["restricted"])) }
  expectRefusal(.submitterNotPermitted(.templateRequired)) { try worker.admit(try spec(["release"])) }
  expectRefusal(.submitterNotPermitted(.presenceRequired)) {
    try worker.admit(try spec(["guarded"], touched: false))
  }
  expectRefusal(.submitterNotPermitted(.unknownTier)) { try worker.admit(try spec(["secret"])) }
  // Evaluated in full, then refused until leases exist.
  expectRefusal(.leasesUnavailable) { try worker.admit(try spec(["guarded"])) }
  expectRefusal(.leasesUnavailable) { try worker.admit(try spec(["routine"], touched: false)) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTouchFromASoftwareHeldPresenceKeyProvesNothing() throws {
  let fleet = try Fleet()
  let roster = try fleet.tieredRoster { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].presenceKey?.protection = KeyProtection(mldsa: .software, ecdsa: .software)
    }
  }
  expectRefusal(.submitterNotPermitted(.presenceKeyNotHardware)) {
    try fleet.worker(roster).admit(
      try fleet.spec(payload: JobPayload(tiers: ["guarded"], task: diagnosticTask), touched: true))
  }
}

/// diamondgate/cerebryte#12: a job spec outside the submitter's scopes is refused by the worker even when the
/// coordinator queued it. The coordinator checks only the signer's kind for submissions; the worker evaluates
/// `jobs.submit` on the exact bytes it is offered. The same spec under an unrestricted grant reaches the worker's
/// later checks, so each refusal is for the scope alone.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSpecOutsideTheSubmittersScopesIsRefusedEvenThoughTheCoordinatorQueuedIt()
  async throws
{
  let fleet = try Fleet()
  var labeled = diagnosticSchedule
  labeled.nodeLabels = ["macos"]
  // The scope, the spec, and what the worker says once the grant is unrestricted: nil for admitted.
  let cases: [(GrantScope, Schedule, JobPayload, WorkerRefusal?)] = [
    (GrantScope(jobClasses: ["build"]), diagnosticSchedule, JobPayload(task: diagnosticTask), nil),
    (
      GrantScope(tiers: ["routine"]), diagnosticSchedule,
      JobPayload(tiers: ["guarded"], task: diagnosticTask),
      .leasesUnavailable
    ),
    (
      GrantScope(repos: ["github.com/acme/*"]), diagnosticSchedule,
      JobPayload(repos: ["github.com/evil/app"], task: diagnosticTask), nil
    ),
    (GrantScope(nodeLabels: ["linux"]), labeled, JobPayload(task: diagnosticTask), nil),
    // Labels confine where the submitter's work may land, by the labels the job requests, never by the node's.
    (GrantScope(nodeLabels: ["macos"]), diagnosticSchedule, JobPayload(task: diagnosticTask), nil),
  ]
  for (scope, schedule, payload, unrestricted) in cases {
    let spec = try fleet.spec(schedule: schedule, payload: payload, touched: true)
    let scoped = try fleet.tieredRoster {
      Fleet.scope("jobs.submit", of: "operator-submit", to: scope, in: &$0)
    }
    let offer = try await Coordinator(fleet, roster: scoped).offer(spec)
    expectRefusal(.submitterNotPermitted(.outOfScope)) {
      try fleet.worker(scoped).admit(
        jobID: offer.jobID, attempt: offer.attempt, spec: offer.jobSpec, history: .none)
    }
    let open = try fleet.tieredRoster()
    let reoffer = try await Coordinator(fleet, roster: open).offer(spec)
    let admit = {
      try fleet.worker(open).admit(
        jobID: reoffer.jobID, attempt: reoffer.attempt, spec: reoffer.jobSpec, history: .none)
    }
    if let unrestricted {
      expectRefusal(unrestricted, admit)
    } else {
      #expect(try admit().jobID == offer.jobID)
    }
  }
}

// MARK: - What this engine runs

@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyBuiltInTasksRunAndOnlyAsTheirOwnClass() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  var build = diagnosticSchedule
  build.jobClass = "build"
  expectRefusal(.unsupportedTask("the task runs only as its own built-in class")) {
    try worker.admit(try fleet.spec(schedule: build))
  }
  var reserved = diagnosticSchedule
  reserved.jobClass = "cerebryte.other"
  expectRefusal(.unsupportedTask("the task runs only as its own built-in class")) {
    try worker.admit(try fleet.spec(schedule: reserved))
  }
  expectRefusal(.unsupportedTask("the task is not supported")) {
    try worker.admit(try fleet.spec(payload: JobPayload(task: .unsupported(kind: "container", members: [:]))))
  }
}
