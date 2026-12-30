import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation

/// A signed request that passed every check except replay recording.
struct CheckedRequest<Body: Sendable>: Sendable {
  /// The exact bytes received.
  let encoded: Data
  /// Nil when the object was already recorded: a repeat, answered idempotently or refused as `replayed`.
  let checked: CheckedObject?
  /// The verifier that checked it; only it can commit it.
  let verifier: SignedObjectVerifier
  let object: SignedObject
  let signer: RosterIdentity
  let body: Body
  let trust: RosterHolder.Trust
  /// What the object's signatures prove, checked against ``trust``; a repeat's as much as a first copy's.
  let evidence: AuthorizationEvidence

  var isRepeat: Bool { checked == nil }
  var contentHash: Data { object.contentHash }
}

/// Courtesy verification of signed requests against the coordinator's roster (docs/spec/job-queue.md,
/// "What the coordinator checks"). The coordinator holds no authority: workers and the vault verify the same
/// bytes again, so this only drops junk and gives the queue an authenticated signer.
struct RequestGate: Sendable {
  let roster: RosterHolder
  let clock: any VerifyingClock
  let replayStore: any ReplayStore

  /// Every check of docs/spec/signed-object.md except recording the object against replay, then the
  /// identity-kind gate and the strict body decode, under `trust`, the roster held now unless given. The audience
  /// and the longest lifetime are the job objects' unless given.
  func check<Body: Codable & Sendable>(
    _ encoded: Data, as type: ObjectType, from kinds: Set<IdentityKind>, body: Body.Type,
    audience: String? = nil, maximumLifetimes: [ObjectType: Int64] = JobObjects.maximumLifetimes,
    under trust: RosterHolder.Trust? = nil
  ) throws(QueueRejection) -> CheckedRequest<Body> {
    guard let trust = trust ?? roster.current else { throw .rosterUnavailable }
    let document = trust.roster.document
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: document.fleetID, audiences: [audience ?? JobObjects.audience(for: type)],
        minimumSuite: SignatureSuite(rawValue: document.minimumSuite),
        maximumLifetimes: maximumLifetimes),
      clock: clock, replayStore: replayStore)
    let checked: CheckedObject?
    let object: SignedObject
    let evidence: AuthorizationEvidence
    do {
      do {
        let result = try verifier.check(
          encoded, expecting: type, signers: trust.roster, highestEpochSeen: trust.highestEpochSeen)
        checked = result
        object = result.object
        evidence = AuthorizationEvidence(result)
      } catch .replayed {
        // A repeat is answered only once it passes every other check again, its signers' standing included.
        let repeated = try verifier.checkRepeat(
          encoded, expecting: type, signers: trust.roster, highestEpochSeen: trust.highestEpochSeen)
        checked = nil
        object = repeated.object
        evidence = AuthorizationEvidence(repeated)
      }
    } catch {
      throw .object(error)
    }
    guard case .rosterKey(let id) = object.header.signer,
      let signer = document.identities.first(where: { $0.id == id })
    else { throw .object(.unknownSigner) }
    guard kinds.contains(signer.kind) else { throw .wrongIdentityKind }
    let decoded: Body
    do {
      decoded = try StrictJSONBody.decode(Body.self, from: object.body)
    } catch {
      throw .body(error)
    }
    return CheckedRequest(
      encoded: encoded, checked: checked, verifier: verifier, object: object, signer: signer, body: decoded,
      trust: trust, evidence: evidence)
  }
}

extension CheckedRequest {
  /// Records the object against replay inside the caller's transaction on `connection`, so the record and the
  /// change it allows commit or roll back together. Nil when a copy was recorded first: the caller answers it
  /// as a repeat.
  func commit(in connection: Connection) throws(QueueRejection) -> VerifiedObject? {
    guard let checked else { return nil }
    do {
      return try verifier.commit(checked) { key, retainUntil, now in
        try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: now, in: connection)
      }
    } catch .replayed {
      return nil
    } catch {
      throw .object(error)
    }
  }
}
