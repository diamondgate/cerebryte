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
  case invalidPayload(InvalidPayload)
  /// This node's own `node.jobs.run` does not cover the job; the reason is the evaluator's.
  case nodeNotPermitted(AuthorizationDenial)
  /// The job requests a label this node does not have in the roster.
  case labelsNotMatched
  /// The submitter's `jobs.submit` does not cover the job; the reason is the evaluator's.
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
    default: nil
    }
  }

  /// Refuses nothing: the worker fetches the newer roster or retries the store, since a refusal would exclude it
  /// from the job for good.
  public var isTransient: Bool { self == .object(.rosterStale) || self == .object(.replayStoreUnavailable) }
}

/// What this worker recorded of the offered job before, from its own state, found by the offer's job id. The job id
/// is the spec's content hash, so a history means this worker recorded these exact bytes.
public struct JobHistory: Equatable, Sendable {
  /// The highest attempt of the job this worker recorded; 0 for none.
  public var highestAttempt: Int64
  /// Whether an earlier attempt of the job began executing on this worker.
  public var executed: Bool

  /// A job this worker never recorded.
  public static let none = JobHistory(highestAttempt: 0, executed: false)

  public init(highestAttempt: Int64, executed: Bool) {
    self.highestAttempt = highestAttempt
    self.executed = executed
  }

  /// Whether this worker may take `attempt` of the job: only above every attempt it recorded, and never again
  /// for a job with side effects that already began executing here.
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
  /// Nil when the spec was already recorded: a later attempt of a job this worker has seen.
  fileprivate let checked: CheckedObject?

  public var isRepeat: Bool { checked == nil }
}

/// The checks a worker makes on the signed objects the coordinator relays to it, against its own roster
/// (docs/spec/worker.md). The coordinator holds no authority, so nothing it says is taken on trust. Pure apart from
/// the clock and the replay store: no other I/O.
public struct WorkerVerifier: Sendable {
  public let roster: VerifiedRoster
  /// Raised only from vault-signed rosters, never from other objects.
  public let highestEpochSeen: UInt64
  /// This worker's roster id.
  public let node: String
  private let clock: any WallClock
  private let verifier: SignedObjectVerifier

  public init(
    roster: VerifiedRoster, highestEpochSeen: UInt64, node: String, clock: any WallClock,
    replayStore: any ReplayStore
  ) {
    self.roster = roster
    self.highestEpochSeen = highestEpochSeen
    self.node = node
    self.clock = clock
    verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: roster.document.fleetID, audiences: ["workers"],
        minimumSuite: SignatureSuite(rawValue: roster.document.minimumSuite),
        maximumLifetimes: JobObjects.maximumLifetimes),
      clock: clock, replayStore: replayStore)
  }

  /// Every check of an offered attempt, in order, recording nothing.
  ///
  /// - Parameter history: what this worker recorded of the job, from its own state.
  public func admit(
    jobID: String, attempt: Int64, spec encoded: Data, history: JobHistory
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
    let (object, checked, evidence) = try check(encoded, as: .jobSpec, seenBefore: history.highestAttempt > 0)
    let submitter = try signer(of: object)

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
    let payload: ValidPayload
    do {
      payload = try body.decodedPayload()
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

    // 6. What this engine runs.
    guard payload.task.isSupported else {
      throw .unsupportedTask("task \(payload.task.kind) is not supported")
    }
    guard payload.task.runs(as: schedule.jobClass) else {
      throw .unsupportedTask("task \(payload.task.kind) runs only as its own built-in class")
    }
    guard payload.tiers.isEmpty else { throw .leasesUnavailable }

    return AdmittedJob(
      jobID: jobID, attempt: attempt, submitter: submitter.id, schedule: schedule, payload: payload,
      expiresAt: object.header.expiresAt, checked: checked)
  }

  /// Records a first copy against replay; a repeat was recorded already. A copy committed first makes this one a
  /// replay.
  public func commit(_ job: AdmittedJob) throws(WorkerRefusal) {
    guard let checked = job.checked else { return }
    do {
      _ = try verifier.commit(checked)
    } catch {
      throw .object(error)
    }
  }

  /// The signed-object checks. An object already recorded is taken as a repeat only for a job this worker
  /// recorded: another object under the same signer and unique id is a replay.
  private func check(
    _ encoded: Data, as type: ObjectType, seenBefore: Bool
  ) throws(WorkerRefusal) -> (SignedObject, CheckedObject?, AuthorizationEvidence) {
    do {
      do {
        let checked = try verifier.check(
          encoded, expecting: type, signers: roster, highestEpochSeen: highestEpochSeen)
        return (checked.object, checked, AuthorizationEvidence(checked))
      } catch .replayed where seenBefore {
        // A repeat passes every other check again, its signers' standing included.
        let repeated = try verifier.checkRepeat(
          encoded, expecting: type, signers: roster, highestEpochSeen: highestEpochSeen)
        return (repeated.object, nil, AuthorizationEvidence(repeated))
      }
    } catch {
      throw .object(error)
    }
  }

  /// The roster identity that signed `object`, which must be of a kind that submits jobs.
  private func signer(of object: SignedObject) throws(WorkerRefusal) -> RosterIdentity {
    guard case .rosterKey(let id) = object.header.signer,
      let identity = roster.document.identities.first(where: { $0.id == id })
    else { throw .object(.unknownSigner) }
    guard JobObjects.submitterKinds.contains(identity.kind) else { throw .wrongIdentityKind }
    return identity
  }
}
