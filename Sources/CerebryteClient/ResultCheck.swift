import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// What the client makes of a job's `result_object`: the worker's own signed word on how an attempt ended, or why it
/// is not that. The coordinator holds no authority, so a result is called verified only once its signature checks
/// out here.
public enum ResultVerdict: Equatable, Sendable {
  /// Signed by `node`, an active node of the client's roster allowed to report results when it signed, for this job
  /// and an attempt the job lists as that node's.
  case verified(ResultBody, node: String)
  /// The stable reason it does not verify.
  case unverified(String)
}

/// Checks a job's `result_object` (docs/spec/job-spec.md, "attempt-result") against the client's own roster, with
/// the verifier every signed object passes. A result is kept long after its few minutes of validity, so it is judged
/// as of when it was signed, as a stored object is: its times against its own issued-at, and its signer's standing and
/// key in the roster held now. A signer suspended or revoked since, or an epoch the roster has left, leaves it
/// unverified: that fails safe.
public enum ResultCheck {
  /// - Parameter attempts: the job's attempts as the coordinator lists them, by number and node.
  public static func verdict(
    on resultObject: Data, of jobID: String, attempts: [(number: Int64, node: String)], under held: HeldRoster
  ) -> ResultVerdict {
    do throws(ResultRefusal) {
      let (body, node) = try verified(resultObject, of: jobID, attempts: attempts, under: held)
      return .verified(body, node: node)
    } catch {
      return .unverified(error.reason)
    }
  }

  private static func verified(
    _ encoded: Data, of jobID: String, attempts: [(number: Int64, node: String)], under held: HeldRoster
  ) throws(ResultRefusal) -> (ResultBody, String) {
    let issuedAt = try parsed(encoded).header.issuedAt
    let roster = held.head
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: roster.document.fleetID, audiences: [JobObjects.audience(for: .attemptResult)],
        minimumSuite: SignatureSuite(rawValue: roster.document.minimumSuite),
        maximumLifetimes: JobObjects.maximumLifetimes),
      clock: SignedAt(seconds: issuedAt), replayStore: InMemoryReplayStore())
    let object = try checked(encoded, by: verifier, under: held).object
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

  private static func parsed(_ encoded: Data) throws(ResultRefusal) -> SignedObject {
    do {
      return try SignedObject(parsing: encoded)
    } catch {
      throw .reason(error.rawValue)
    }
  }

  private static func checked(
    _ encoded: Data, by verifier: SignedObjectVerifier, under held: HeldRoster
  ) throws(ResultRefusal) -> CheckedObject {
    do {
      return try verifier.check(
        encoded, expecting: .attemptResult, signers: held.head, highestEpochSeen: held.highestEpochSeen)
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

private enum ResultRefusal: Error {
  case reason(String)

  var reason: String {
    switch self {
    case .reason(let reason): reason
    }
  }
}

/// A wall clock stopped at the second an object was signed.
private struct SignedAt: WallClock {
  let seconds: Int64

  func now() -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}
