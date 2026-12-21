import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation

/// A job spec ready to submit, its payload sealed (docs/spec/sealed-box.md), and how its recipients were chosen.
public struct SealedJob: Sendable {
  /// The signed `job-spec`, exact bytes.
  public let signed: Data
  /// The spec's content hash, lowercase hex.
  public let jobID: String
  /// The nodes it is sealed to, in ascending byte order.
  public let recipients: [String]
  /// Nodes whose grant covers the job but that are not recipients, and why.
  public let leftOut: [RecipientSelection.LeftOut]
  /// Prekeys of the directory that failed their checks, and why.
  public let refused: [DirectoryPrekeys.Refused]
}

/// Why a request was not signed. Nothing was sent.
public enum JobRequestError: Error, Equatable, Sendable {
  /// A worker would refuse the job: the detail says why.
  case invalidJob(String)
  /// Not a job id: 64 lowercase hex digits.
  case invalidJobID
  /// The client's grant needs a touch on the device for this request, which it cannot give: it holds no presence
  /// key.
  case presenceRequired
  /// The payload could not be sealed; with no recipient, since a job is never sent in cleartext.
  case notSealed(SealingError)
  case signingFailed

  public var reason: String {
    switch self {
    case .invalidJob: "invalid_job"
    case .invalidJobID: "invalid_job_id"
    case .presenceRequired: "presence_required"
    case .notSealed(let error): error.rawValue
    case .signingFailed: "signing_failed"
    }
  }
}

/// The signed requests a client makes (docs/spec/job-spec.md), each by its own identity key under the roster it holds:
/// reading the prekey directory, submitting a job sealed to the nodes the directory offers prekeys for, checked
/// against the client's roster and never on the coordinator's word, and canceling a job. The client holds no presence
/// key, so a request its grant allows only with a touch is refused here, before anything is signed.
public struct JobRequests: Sendable {
  /// How long a job spec stays valid: an hour to be placed and run.
  public static let jobLifetime: Int64 = 3600
  /// The longest a cancel may live.
  public static let cancelLifetime: Int64 = 300

  private let identity: SessionIdentity
  private let clock: any VerifyingClock & SigningClock

  public init(identity: SessionIdentity, clock: any VerifyingClock & SigningClock) {
    self.identity = identity
    self.clock = clock
  }

  /// A signed `directory-request` for the rosters after `held`'s head and the prekeys of every node.
  public func directoryRequest(under held: HeldRoster) throws(JobRequestError) -> Data {
    try sign(
      .directoryRequest, body: DirectoryRequestBody(), under: held,
      lifetime: ClientRoster.directoryRequestLifetime)
  }

  /// A job spec with `payload` sealed to every node whose grant covers `schedule` and whose prekey in `prekeys`, a
  /// directory's, passes its checks under `held`. A job no node could open is not signed.
  public func job(
    _ schedule: Schedule, payload: JobPayload, prekeys: [Data], under held: HeldRoster
  ) throws(JobRequestError) -> SealedJob {
    let plaintext = try Self.encoded(payload)
    let valid = try Self.validated(schedule, payload: plaintext)
    let now = wholeSeconds(clock.now())
    let attributes = RequestAttributes(
      jobClass: valid.jobClass, nodeLabels: Set(valid.nodeLabels), tiers: Set(payload.tiers ?? []),
      repos: Set(payload.repos ?? []))
    try requireNoTouch(
      GrantEvaluator(roster: held.head).evaluate(
        .jobsSubmit, by: identity.id, attributes: attributes, evidence: .none, at: now))
    let checked = DirectoryPrekeys(
      prekeys, under: held.head, highestEpochSeen: held.highestEpochSeen, clock: clock)
    let selection = RecipientSelection(for: valid, in: held.head, prekeys: checked.prekeys, at: now)
    let uniqueID = SignedObjectHeader.newUniqueID()
    let sealed = try Self.sealed(
      plaintext, to: selection.recipients,
      binding: JobPayloadSeal.binding(
        fleetID: held.head.document.fleetID, signer: .rosterKey(identity.id), uniqueID: uniqueID))
    let signed = try sign(
      .jobSpec, body: JobSpecBody(schedule: schedule, payload: sealed), under: held,
      lifetime: Self.jobLifetime,
      uniqueID: uniqueID)
    return SealedJob(
      signed: signed, jobID: try SignedObject.contentHash(of: signed),
      recipients: selection.prekeys.map(\.node), leftOut: selection.leftOut, refused: checked.refused)
  }

  /// A signed `job-cancel` of `jobID`.
  public func cancel(_ jobID: String, under held: HeldRoster) throws(JobRequestError) -> Data {
    guard Data(lowercaseHex: jobID, count: 32) != nil else { throw .invalidJobID }
    try requireNoTouch(
      GrantEvaluator(roster: held.head).holds(
        .jobsCancel, by: identity.id, evidence: .none, at: wholeSeconds(clock.now())))
    return try sign(.jobCancel, body: CancelBody(jobID: jobID), under: held, lifetime: Self.cancelLifetime)
  }

  /// Refuses a request that only a presence signature would allow. Any other denial is the coordinator's and the
  /// workers' to make, under the rosters they hold.
  private func requireNoTouch(_ decision: AuthorizationDecision) throws(JobRequestError) {
    if case .denied(.presenceRequired) = decision { throw .presenceRequired }
  }

  private static func encoded(_ payload: JobPayload) throws(JobRequestError) -> Data {
    do {
      return try JSONEncoder().encode(payload)
    } catch {
      throw .invalidJob("the payload does not encode")
    }
  }

  /// The schedule as a worker checks it, once the payload is one a worker decodes.
  private static func validated(_ schedule: Schedule, payload: Data) throws(JobRequestError) -> ValidSchedule
  {
    do {
      _ = try ValidPayload(decoding: payload)
    } catch {
      throw .invalidJob(error.detail)
    }
    do {
      return try JobSpecBody(schedule: schedule, payload: payload).validated()
    } catch {
      throw .invalidJob(error.detail ?? error.reason)
    }
  }

  private static func sealed(
    _ plaintext: Data, to recipients: [SealRecipient], binding: SealBinding
  ) throws(JobRequestError) -> Data {
    do {
      return try SealedBox.seal(plaintext, to: recipients, binding: binding)
    } catch {
      throw .notSealed(error)
    }
  }

  private func sign(
    _ type: ObjectType, body: some Encodable, under held: HeldRoster, lifetime: Int64,
    uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws(JobRequestError) -> Data {
    let signer = RosterKeySigner(
      id: identity.id, key: identity.key, fleetID: held.head.document.fleetID, clock: clock)
    do {
      return try signer.sign(
        type, body: body, rosterVersion: held.head.rosterVersion, epoch: held.highestEpochSeen,
        lifetime: lifetime, audience: JobObjects.audience(for: type), uniqueID: uniqueID
      ).encoded
    } catch {
      throw .signingFailed
    }
  }
}

extension SignedObject {
  /// The job id of a signed job spec: its content hash, lowercase hex.
  fileprivate static func contentHash(of signed: Data) throws(JobRequestError) -> String {
    do {
      return try SignedObject(parsing: signed).contentHash.lowercaseHex
    } catch {
      throw .signingFailed
    }
  }
}
