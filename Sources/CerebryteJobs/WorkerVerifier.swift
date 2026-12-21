import CerebryteProtocol
import Foundation

/// Why a worker refuses an offered job (docs/spec/worker.md, "Verifying a job spec"). ``reason`` is the stable
/// token of the `refused` result the worker reports.
public enum WorkerRefusal: Error, Equatable, Sendable {
  /// The offer's job id is not the spec's content hash, or its attempt number is below 1.
  case offerMismatch(String)
  /// The attempt is not above every attempt this worker recorded for the job, or the job has side effects and
  /// already began executing here.
  case staleOffer
  /// The signed object failed verification; the signed-object reason is used as is.
  case object(SignedObjectRejection)
  /// The spec is not signed by an identity kind that may submit jobs.
  case wrongIdentityKind
  /// The body is not strict I-JSON for its type.
  case body(StrictJSONBodyError)
  /// The body decoded but breaks a rule of the job objects.
  case invalidBody(JobBodyError)
  /// The payload is not a box this node opens; the reason is the box's.
  case sealedPayload(PayloadSealRejection)
  case invalidPayload(InvalidPayload)
  /// This node's own `node.jobs.run` does not cover the job; the reason is the evaluator's, the detail the
  /// permission.
  case nodeNotPermitted(AuthorizationDenial)
  /// The job requests a label this node does not have in the roster.
  case labelsNotMatched
  /// The submitter's `jobs.submit` does not cover the job; the reason is the evaluator's, the detail the
  /// permission.
  case submitterNotPermitted(AuthorizationDenial)
  /// This engine does not run the task, or not as the job's class.
  case unsupportedTask(String)
  /// The job names a secret tier, and no lease can be issued yet.
  case leasesUnavailable

  public var reason: String {
    switch self {
    case .offerMismatch: "offer_mismatch"
    case .staleOffer: "stale_offer"
    case .object(let rejection): rejection.rawValue
    case .wrongIdentityKind: "wrong_identity_kind"
    case .body(let error): error.rawValue
    case .invalidBody(let error): error.reason
    case .sealedPayload(let rejection): rejection.reason
    case .invalidPayload(let error): error.reason
    case .nodeNotPermitted(let denial), .submitterNotPermitted(let denial): denial.rawValue
    case .labelsNotMatched: "labels_not_matched"
    case .unsupportedTask: "unsupported_task"
    case .leasesUnavailable: "leases_unavailable"
    }
  }

  public var detail: String? {
    switch self {
    case .offerMismatch(let detail), .unsupportedTask(let detail): detail
    case .invalidBody(let error): error.detail
    case .invalidPayload(let error): error.detail
    case .nodeNotPermitted: Permission.nodeJobsRun.name
    case .submitterNotPermitted: Permission.jobsSubmit.name
    default: nil
    }
  }

  /// What the worker does instead of refusing, since a refusal would exclude it from the job for good; nil for a
  /// refusal it reports.
  public var recovery: Recovery? {
    guard case .object(let rejection) = self else { return nil }
    return Recovery(rejection)
  }
}

/// What a worker does when a check fails for a reason of its own, not the object's: it refuses nothing
/// (docs/spec/worker.md, "What refuses nothing").
public enum Recovery: Equatable, Sendable {
  /// The object names a newer roster than the worker holds: fetch it, build a verifier for it and check again.
  case fetchRoster
  /// The replay store failed: retry it.
  case retryStore
  /// Checked by another verifier: one for a roster since replaced, a rebuilt one, or another node's. Admit or
  /// check the object again through the verifier for the roster now held, and commit that; never commit the same
  /// admission again.
  case checkAgain

  init?(_ rejection: SignedObjectRejection) {
    switch rejection {
    case .rosterStale: self = .fetchRoster
    case .replayStoreUnavailable: self = .retryStore
    case .checkedByAnotherVerifier: self = .checkAgain
    default: return nil
    }
  }
}

/// What this worker recorded of the offered job before, from its own state, found by the offer's job id. The job id
/// is the spec's content hash, so a history means this worker recorded these exact bytes.
public struct JobHistory: Equatable, Sendable {
  /// The highest attempt of the job this worker recorded; 0 for none.
  public var highestAttempt: Int64
  /// Whether an earlier attempt of the job began executing on this worker, or has not ended and still may.
  public var executed: Bool

  /// A job this worker never recorded.
  public static let none = JobHistory(highestAttempt: 0, executed: false)

  public init(highestAttempt: Int64, executed: Bool) {
    self.highestAttempt = highestAttempt
    self.executed = executed
  }

  /// Whether this worker may take `attempt` of the job: only above every attempt it recorded, and never again
  /// for a job with side effects that began executing here or still may.
  public func admits(attempt: Int64, retrySafety: RetrySafety) -> Bool {
    attempt > highestAttempt && !(executed && retrySafety == .sideEffects)
  }
}

/// A job spec that passed every check of the worker but local admission, not yet recorded against replay.
public struct AdmittedJob: Sendable {
  public let jobID: String
  public let attempt: Int64
  /// The submitter's roster id.
  public let submitter: String
  public let schedule: ValidSchedule
  public let payload: ValidPayload
  /// Unix seconds: the spec's own expiry.
  public let expiresAt: Int64
  /// Logged by the caller on every acceptance, repeats included (docs/spec/signed-object.md).
  public let acceptedUnderDevelopmentKey: Bool
  fileprivate let admission: Admission

  /// The spec was already recorded: a later attempt of a job this worker has seen.
  public var isRepeat: Bool {
    if case .repeated = admission { return true }
    return false
  }
}

/// What a worker's check of a spec left to do at commit: record a first copy, or confirm a repeat.
private enum Admission: Sendable {
  case first(CheckedObject)
  case repeated(RepeatedObject)
}

/// The checks a worker makes on the signed objects the coordinator relays to it, against its own roster
/// (docs/spec/worker.md). The coordinator holds no authority, so nothing it says is taken on trust. Pure apart from
/// the clock and the replay store: no other I/O.
///
/// One verifier serves one roster. Build a new one whenever the roster changes, and always check and commit
/// through the one for the roster currently held: a commit through any other verifier is refused.
public struct WorkerVerifier: Sendable {
  public let roster: VerifiedRoster
  /// Raised only from vault-signed rosters, never from other objects.
  public let highestEpochSeen: UInt64
  /// This worker's roster id.
  public let node: String
  private let clock: any VerifyingClock
  private let replayStore: any ReplayStore
  private let verifier: SignedObjectVerifier

  public init(
    roster: VerifiedRoster, highestEpochSeen: UInt64, node: String, clock: any VerifyingClock,
    replayStore: any ReplayStore
  ) {
    self.roster = roster
    self.highestEpochSeen = highestEpochSeen
    self.node = node
    self.clock = clock
    self.replayStore = replayStore
    verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: roster.document.fleetID, audiences: ["workers"],
        minimumSuite: SignatureSuite(rawValue: roster.document.minimumSuite),
        maximumLifetimes: JobObjects.maximumLifetimes),
      clock: clock, replayStore: replayStore)
  }

  /// Every check of an offered attempt, in order, recording nothing. Commit the result through this same verifier,
  /// while its roster is still the one held.
  ///
  /// - Parameters:
  ///   - history: what this worker recorded of the job, from its own state.
  ///   - privateKey: the private prekey this node holds for a prekey id, or nil.
  public func admit(
    jobID: String, attempt: Int64, spec encoded: Data, history: JobHistory,
    privateKey: (UUID) -> PrekeyPrivateKey?
  ) throws(WorkerRefusal) -> AdmittedJob {
    // 0. The offer names this spec.
    let contentHash: Data
    do {
      contentHash = try SignedObject(parsing: encoded).contentHash
    } catch {
      throw .object(error)
    }
    guard jobID == contentHash.lowercaseHex else {
      throw .offerMismatch("job_id is not the spec's content hash")
    }
    guard attempt >= 1 else { throw .offerMismatch("attempt numbers start at 1") }

    // 1, 2. The signed object, and who signed it.
    let (object, admission, evidence, underDevelopmentKey):
      (SignedObject, Admission, AuthorizationEvidence, Bool)
    let submitter: RosterIdentity
    do {
      (object, admission, evidence, underDevelopmentKey) = try check(
        encoded, seenBefore: history.highestAttempt > 0)
      submitter = try signer(of: object)
    } catch {
      throw .object(error)
    }
    guard JobObjects.submitterKinds.contains(submitter.kind) else { throw .wrongIdentityKind }

    // 3. The body, and this worker's record of the job.
    let body: JobSpecBody
    do {
      body = try StrictJSONBody.decode(JobSpecBody.self, from: object.body)
    } catch {
      throw .body(error)
    }
    let schedule: ValidSchedule
    do {
      schedule = try body.validated()
    } catch {
      throw .invalidBody(error)
    }
    // The payload is opened here, after the schedule and before its own rules; its plaintext is never stored.
    let plaintext: Data
    do {
      plaintext = try body.openedPayload(
        of: object.header, as: node, minimumSuite: SignatureSuite(rawValue: roster.document.minimumSuite),
        privateKey: privateKey)
    } catch {
      throw .sealedPayload(error)
    }
    let payload: ValidPayload
    do {
      payload = try ValidPayload(decoding: plaintext)
    } catch {
      throw .invalidPayload(error)
    }
    guard history.admits(attempt: attempt, retrySafety: schedule.retrySafety) else { throw .staleOffer }

    // 4. This node's own entitlement and placement, before the submitter's: a node never runs work outside its
    // own grant, whatever the coordinator offers it.
    let now = wholeSeconds(clock.now())
    let grants = GrantEvaluator(roster: roster)
    let labels = Set(roster.document.identities.first { $0.id == node }?.labels ?? [])
    let run = grants.evaluate(
      .nodeJobsRun, by: node, attributes: RequestAttributes(jobClass: schedule.jobClass, nodeLabels: labels),
      evidence: .none, at: now)
    if case .denied(let denial) = run { throw .nodeNotPermitted(denial) }
    guard schedule.nodeLabels.allSatisfy(labels.contains) else { throw .labelsNotMatched }

    // 5. The submitter's grant, even though the coordinator queued the job.
    let submit = grants.evaluate(
      .jobsSubmit, by: submitter.id,
      attributes: RequestAttributes(
        jobClass: schedule.jobClass, nodeLabels: Set(schedule.nodeLabels), tiers: payload.tiers,
        repos: payload.repos),
      evidence: evidence, at: now)
    if case .denied(let denial) = submit { throw .submitterNotPermitted(denial) }

    // 6. What this engine runs. The details are fixed: the task came out of the sealed payload, and a refusal's
    // detail is logged.
    guard payload.task.isSupported else { throw .unsupportedTask("the task is not supported") }
    guard payload.task.runs(as: schedule.jobClass) else {
      throw .unsupportedTask("the task runs only as its own built-in class")
    }
    guard payload.tiers.isEmpty else { throw .leasesUnavailable }

    return AdmittedJob(
      jobID: jobID, attempt: attempt, submitter: submitter.id, schedule: schedule, payload: payload,
      expiresAt: object.header.expiresAt, acceptedUnderDevelopmentKey: underDevelopmentKey,
      admission: admission)
  }

  /// Records a first copy against replay; a repeat was recorded already, so it is only confirmed. Either way the job
  /// must have been admitted by this verifier, and it and its signer must not have expired since (otherwise
  /// ``SignedObjectRejection/checkedByAnotherVerifier``, ``SignedObjectRejection/expired`` or
  /// ``SignedObjectRejection/signerExpired``). A copy committed first makes this one
  /// a replay.
  public func commit(_ job: AdmittedJob) throws(WorkerRefusal) {
    try commit(job, recording: replayStore.insert)
  }

  /// As `commit(_:)`, recording through `insert` inside the caller's transaction, so the replay
  /// record and the attempt it allows are written together. Package-internal, as for
  /// ``SignedObjectVerifier``: an `insert` that records nothing would turn off replay protection.
  package func commit(
    _ job: AdmittedJob, recording insert: (ReplayKey, _ retainUntil: Date, _ now: Date) throws -> Bool
  ) throws(WorkerRefusal) {
    do {
      switch job.admission {
      case .first(let checked): _ = try verifier.commit(checked, recording: insert)
      // Recorded already, so nothing to record; but the roster may have changed, or it may have expired since.
      case .repeated(let repeated): try verifier.confirm(repeated)
      }
    } catch {
      throw .object(error)
    }
  }

  /// Whether a cancel relayed with a `stop` makes this worker stop the attempt it was relayed for
  /// (docs/spec/worker.md, "Verifying a cancel"), recording nothing; commit it through this same verifier. A cancel
  /// that fails is not obeyed: the attempt keeps running.
  public func checkCancel(_ encoded: Data, for target: CancelTarget) throws(CancelRefusal) -> AcceptedCancel {
    let contentHash: Data
    do {
      contentHash = try SignedObject(parsing: encoded).contentHash
    } catch {
      throw .object(error)
    }
    // The cancel already obeyed, relayed again with every heartbeat reply until the result lands.
    if contentHash == target.obeyedCancel {
      // It was checked under a roster of the same trust mode, since rosters never chain across modes, and the
      // signer of a cancel is always a roster identity: it carried the roster's mark.
      return AcceptedCancel(
        contentHash: contentHash, acceptedUnderDevelopmentKey: roster.acceptedUnderDevelopmentKey,
        checked: nil)
    }

    let checked: CheckedObject
    let canceller: RosterIdentity
    do {
      checked = try verifier.check(
        encoded, expecting: .jobCancel, signers: roster, highestEpochSeen: highestEpochSeen)
      canceller = try signer(of: checked.object)
    } catch {
      throw .object(error)
    }
    guard JobObjects.submitterKinds.contains(canceller.kind) else { throw .wrongIdentityKind }
    let body: CancelBody
    do {
      body = try StrictJSONBody.decode(CancelBody.self, from: checked.object.body)
    } catch {
      throw .body(error)
    }
    guard body.jobID == target.jobID else { throw .jobMismatch }
    guard canceller.id == target.submitter else { throw .notOwn }
    let decision = GrantEvaluator(roster: roster).evaluate(
      .jobsCancel, by: canceller.id, attributes: RequestAttributes(jobClass: target.jobClass, own: true),
      evidence: AuthorizationEvidence(checked), at: wholeSeconds(clock.now()))
    if case .denied(let denial) = decision { throw .permissionDenied(denial) }
    return AcceptedCancel(
      contentHash: contentHash, acceptedUnderDevelopmentKey: checked.acceptedUnderDevelopmentKey,
      checked: checked)
  }

  /// Records a cancel obeyed for the first time against replay; one delivered again was recorded already.
  public func commit(_ cancel: AcceptedCancel) throws(CancelRefusal) {
    try commit(cancel, recording: replayStore.insert)
  }

  /// As `commit(_:)`, recording through `insert` inside the caller's transaction, so the replay
  /// record and the obeyed cancel kept with the attempt are written together.
  package func commit(
    _ cancel: AcceptedCancel, recording insert: (ReplayKey, _ retainUntil: Date, _ now: Date) throws -> Bool
  ) throws(CancelRefusal) {
    // A cancel delivered again records nothing and needs no confirming: it was checked and recorded when first
    // obeyed, and obeying it again only keeps stopping an attempt its submitter already cancelled.
    guard let checked = cancel.checked else { return }
    do {
      _ = try verifier.commit(checked, recording: insert)
    } catch {
      throw .object(error)
    }
  }

  /// The signed-object checks for a job spec. An object already recorded is taken as a repeat only for a job this
  /// worker recorded: another object under the same signer and unique id is a replay.
  private func check(
    _ encoded: Data, seenBefore: Bool
  ) throws(SignedObjectRejection) -> (SignedObject, Admission, AuthorizationEvidence, Bool) {
    do {
      let checked = try verifier.check(
        encoded, expecting: .jobSpec, signers: roster, highestEpochSeen: highestEpochSeen)
      return (
        checked.object, .first(checked), AuthorizationEvidence(checked), checked.acceptedUnderDevelopmentKey
      )
    } catch .replayed where seenBefore {
      // A repeat passes every other check again, its signers' standing included.
      let repeated = try verifier.checkRepeat(
        encoded, expecting: .jobSpec, signers: roster, highestEpochSeen: highestEpochSeen)
      return (
        repeated.object, .repeated(repeated), AuthorizationEvidence(repeated),
        repeated.acceptedUnderDevelopmentKey
      )
    }
  }

  /// The roster identity that signed `object`.
  private func signer(of object: SignedObject) throws(SignedObjectRejection) -> RosterIdentity {
    guard case .rosterKey(let id) = object.header.signer,
      let identity = roster.document.identities.first(where: { $0.id == id })
    else { throw .unknownSigner }
    return identity
  }
}

/// Why a worker does not obey a relayed cancel (docs/spec/worker.md, "Verifying a cancel"). ``reason`` is the
/// stable token it logs.
public enum CancelRefusal: Error, Equatable, Sendable {
  /// The signed object failed verification; the signed-object reason is used as is.
  case object(SignedObjectRejection)
  /// The cancel is not signed by an identity kind that may submit jobs.
  case wrongIdentityKind
  /// The body is not strict I-JSON for its type.
  case body(StrictJSONBodyError)
  /// The cancel names another job than the attempt's.
  case jobMismatch
  /// The cancel is signed by another identity than the one that submitted the job.
  case notOwn
  /// The canceller's `jobs.cancel` does not cover the job; the reason is the evaluator's.
  case permissionDenied(AuthorizationDenial)

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .wrongIdentityKind: "wrong_identity_kind"
    case .body(let error): error.rawValue
    case .jobMismatch: "job_mismatch"
    case .notOwn: "not_own"
    case .permissionDenied(let denial): denial.rawValue
    }
  }

  /// What the worker does instead of not obeying the cancel; nil when the cancel is not obeyed. Either way the
  /// cancel arrives again with the next reply.
  public var recovery: Recovery? {
    guard case .object(let rejection) = self else { return nil }
    return Recovery(rejection)
  }
}

/// The attempt a relayed cancel arrived for, as the worker recorded it when it admitted the job.
public struct CancelTarget: Equatable, Sendable {
  public var jobID: String
  /// The roster id that signed the job spec.
  public var submitter: String
  public var jobClass: String
  /// The content hash stored with this attempt when this worker first obeyed a cancel for it, if it did. The
  /// match is by content hash alone, so take it from this attempt's own record, never from another attempt's.
  public var obeyedCancel: Data?

  public init(jobID: String, submitter: String, jobClass: String, obeyedCancel: Data? = nil) {
    self.jobID = jobID
    self.submitter = submitter
    self.jobClass = jobClass
    self.obeyedCancel = obeyedCancel
  }
}

/// A cancel the worker obeys, not yet recorded against replay.
public struct AcceptedCancel: Sendable {
  /// Stored on the attempt, so the same cancel relayed again is obeyed without another check.
  public let contentHash: Data
  /// Logged by the caller on every acceptance, a cancel delivered again included (docs/spec/signed-object.md).
  public let acceptedUnderDevelopmentKey: Bool
  /// Nil for the cancel already obeyed, relayed again.
  fileprivate let checked: CheckedObject?

  public var isRedelivery: Bool { checked == nil }
}
