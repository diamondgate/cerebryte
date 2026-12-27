import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// What the client makes of a job's `result_object`: the worker's own signed word on how an attempt ended, or why it
/// is not that. The coordinator holds no authority, so a result is called verified only once it checks out here.
public enum ResultVerdict: Equatable, Sendable {
  /// Signed by `node`, an active node of the client's roster allowed to report results when it signed, for the job
  /// asked about and an attempt the job lists as that node's; a node the client's own spec of the job was sealed to,
  /// whose grant covered that spec's class and labels when it signed.
  case verified(ResultBody, node: String)
  /// The stable reason it does not verify.
  case unverified(String)
}

/// Checks a job's `result_object` (docs/spec/job-spec.md, "attempt-result") against the client's own roster, with
/// the verifier every signed object passes, and against the job spec the client signed for that job, kept in its own
/// state (``SubmittedJobs``), never what the coordinator says the job is. A result is kept long after its few minutes
/// of validity, so it is judged as of when it was signed, as a stored object is: its times against its own issued-at,
/// and its signer's standing, key and grants in the roster held now. A signer suspended or revoked since, or an epoch
/// the roster has left, leaves it unverified: that fails safe.
public enum ResultCheck {
  /// - Parameters:
  ///   - jobID: the job asked about.
  ///   - spec: the signed job spec the client recorded for `jobID`; nil when it holds none, as for a job submitted
  ///     from another state directory.
  ///   - submitter: the client's own roster id, which must have signed `spec`.
  ///   - attempts: the job's attempts as the coordinator lists them, by number and node.
  public static func verdict(
    on resultObject: Data, of jobID: String, spec: Data?, submitter: String,
    attempts: [(number: Int64, node: String)], under held: HeldRoster
  ) -> ResultVerdict {
    do throws(ResultRefusal) {
      guard let spec else { throw .reason("job_spec_not_held") }
      let asked = try ownSpec(spec, of: jobID, by: submitter, under: held)
      let (body, node) = try verified(resultObject, of: jobID, attempts: attempts, under: held)
      try requireRunnable(asked, by: node, at: try parsed(resultObject).header.issuedAt, under: held)
      return .verified(body, node: node)
    } catch {
      return .unverified(error.reason)
    }
  }

  /// What the client's spec of the job asked: its schedule and the nodes its payload was sealed to.
  private struct AskedJob {
    let schedule: Schedule
    let recipients: Set<String>
  }

  /// `spec`, once it is the spec of `jobID` and the client's own: its content hash is the job id, and it verifies as
  /// signed by `submitter`, as of when it was signed.
  private static func ownSpec(
    _ spec: Data, of jobID: String, by submitter: String, under held: HeldRoster
  ) throws(ResultRefusal) -> AskedJob {
    let object = try parsed(spec)
    guard object.contentHash.lowercaseHex == jobID else { throw .reason("job_spec_mismatch") }
    guard case .rosterKey(submitter) = object.header.signer else { throw .reason("job_spec_not_submitters") }
    let checked = try checked(spec, as: .jobSpec, at: object.header.issuedAt, under: held)
    let body = try specBody(checked.object.body)
    guard let payload = StrictJSONBody.bytes(base64: body.payload) else {
      throw .reason("job_spec_unreadable")
    }
    return AskedJob(schedule: body.schedule, recipients: Set(try box(payload).recipients.map(\.id)))
  }

  // One return per helper: no `let` assigned in a `do` with a pattern `catch`, which a Swift 6.3 optimizer pass
  // crashes on.
  private static func specBody(_ body: Data) throws(ResultRefusal) -> JobSpecBody {
    do {
      return try StrictJSONBody.decode(JobSpecBody.self, from: body)
    } catch {
      throw .reason(error.rawValue)
    }
  }

  private static func box(_ payload: Data) throws(ResultRefusal) -> SealedBox {
    do {
      return try SealedBox(parsing: payload)
    } catch {
      throw .reason(error.rawValue)
    }
  }

  private static func verified(
    _ encoded: Data, of jobID: String, attempts: [(number: Int64, node: String)], under held: HeldRoster
  ) throws(ResultRefusal) -> (ResultBody, String) {
    let issuedAt = try parsed(encoded).header.issuedAt
    let roster = held.head
    let object = try checked(encoded, as: .attemptResult, at: issuedAt, under: held).object
    guard case .rosterKey(let node) = object.header.signer,
      roster.document.identities.first(where: { $0.id == node })?.kind == .node
    else { throw .reason("wrong_identity_kind") }
    let body = try decoded(object.body)
    guard body.jobID == jobID else { throw .reason("result_job_mismatch") }
    guard attempts.contains(where: { $0.number == body.attempt && $0.node == node }) else {
      throw .reason("result_attempt_mismatch")
    }
    if case .denied(let denial) = GrantEvaluator(roster: roster).holds(
      .nodeResultsReport, by: node, evidence: .none, at: issuedAt)
    {
      throw .reason(denial.rawValue)
    }
    return (body, node)
  }

  /// Refuses a result from a node that could not have run the job: one its payload was not sealed to, or whose
  /// `node.jobs.run` grant and roster labels did not cover the spec's class and labels when it signed, as the worker
  /// itself checks before it runs a job.
  private static func requireRunnable(
    _ asked: AskedJob, by node: String, at signedAt: Int64, under held: HeldRoster
  ) throws(ResultRefusal) {
    guard asked.recipients.contains(node) else { throw .reason("signer_not_a_recipient") }
    let labels = Set(held.head.document.identities.first { $0.id == node }?.labels ?? [])
    let run = GrantEvaluator(roster: held.head).evaluate(
      .nodeJobsRun, by: node,
      attributes: RequestAttributes(jobClass: asked.schedule.jobClass, nodeLabels: labels), evidence: .none,
      at: signedAt)
    if case .denied(let denial) = run { throw .reason(denial.rawValue) }
    guard (asked.schedule.nodeLabels ?? []).allSatisfy(labels.contains) else {
      throw .reason("labels_not_matched")
    }
  }

  /// `encoded`, checked as an object of `type` under `held` as of `signedAt`.
  static func checked(
    _ encoded: Data, as type: ObjectType, at signedAt: Int64, under held: HeldRoster
  ) throws(ResultRefusal) -> CheckedObject {
    let roster = held.head
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: roster.document.fleetID, audiences: [JobObjects.audience(for: type)],
        minimumSuite: SignatureSuite(rawValue: roster.document.minimumSuite),
        maximumLifetimes: JobObjects.maximumLifetimes),
      clock: SignedAt(seconds: signedAt), replayStore: InMemoryReplayStore())
    do {
      return try verifier.check(
        encoded, expecting: type, signers: roster, highestEpochSeen: held.highestEpochSeen)
    } catch {
      throw .reason(error.rawValue)
    }
  }

  static func parsed(_ encoded: Data) throws(ResultRefusal) -> SignedObject {
    do {
      return try SignedObject(parsing: encoded)
    } catch {
      throw .reason(error.rawValue)
    }
  }

  private static func decoded(_ body: Data) throws(ResultRefusal) -> ResultBody {
    let decoded = try strictlyDecoded(body)
    do {
      try decoded.validated()
    } catch {
      throw .reason(error.reason)
    }
    return decoded
  }

  private static func strictlyDecoded(_ body: Data) throws(ResultRefusal) -> ResultBody {
    do {
      return try StrictJSONBody.decode(ResultBody.self, from: body)
    } catch {
      throw .reason(error.rawValue)
    }
  }
}

/// Why a stored object the client was served does not verify: a stable reason.
enum ResultRefusal: Error {
  case reason(String)

  var reason: String {
    switch self {
    case .reason(let reason): reason
    }
  }
}

/// A wall clock stopped at the second an object was signed.
private struct SignedAt: VerifyingClock {
  let seconds: Int64

  func now() -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}
