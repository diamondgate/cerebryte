import Foundation

/// Why a roster checkpoint was refused. ``reason`` is a stable string suitable as a metric label.
public enum RosterCheckpointRejection: Error, Equatable, Sendable {
  /// The signed object itself failed verification. A checkpoint naming a newer roster than the node holds is
  /// ``SignedObjectRejection/rosterStale``.
  case object(SignedObjectRejection)
  /// The current roster was accepted under the other trust mode.
  case trustModeMismatch
  /// Production: not one identity signature by a vault node of the current roster. Development: not the
  /// development key alone.
  case signersNotAuthorized
  /// The body is not strict I-JSON for a checkpoint.
  case body(StrictJSONBodyError)
  /// `roster_hash` is not 32 bytes.
  case invalidRosterHash
  /// The checkpoint names an older roster than the node's current one.
  case rosterNotCurrent
  /// The checkpoint names the node's roster version with another content hash or epoch: under a genuine
  /// vault signature, two rosters share a version.
  case rosterMismatch

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .trustModeMismatch: "trust_mode_mismatch"
    case .signersNotAuthorized: "signers_not_authorized"
    case .body(let error): error.rawValue
    case .invalidRosterHash: "invalid_roster_hash"
    case .rosterNotCurrent: "roster_not_current"
    case .rosterMismatch: "roster_mismatch"
    }
  }
}

/// A checkpoint that passed verification: at ``issuedAt`` the vault held the named roster as current.
public struct VerifiedCheckpoint: Equatable, Sendable {
  public let rosterVersion: UInt64
  /// The named roster's ``SignedObject/contentHash``.
  public let rosterHash: Data
  public let epoch: UInt64
  /// Unix seconds; how current the node's roster is, is measured from it.
  public let issuedAt: Int64
  public let contentHash: Data
  /// The signed object exactly as verified.
  public let encoded: Data
  public let acceptedUnderDevelopmentKey: Bool

  /// Whether a node holding `held` keeps this one instead: it names a newer roster, or the same roster at a
  /// later time. Freshness never moves backwards.
  public func supersedes(_ held: VerifiedCheckpoint?) -> Bool {
    guard let held else { return true }
    return supersedes(heldRosterVersion: held.rosterVersion, heldIssuedAt: held.issuedAt)
  }

  /// ``supersedes(_:)`` for a held checkpoint known by its roster version and issued-at, as stored.
  package func supersedes(heldRosterVersion: UInt64, heldIssuedAt: Int64) -> Bool {
    if rosterVersion != heldRosterVersion { return rosterVersion > heldRosterVersion }
    return issuedAt > heldIssuedAt
  }
}

/// A checkpoint that passed every check but is not yet recorded against replay. Only the verifier that checked
/// it can commit it.
public struct CheckedCheckpoint: Sendable {
  fileprivate let pending: VerifiedCheckpoint
  fileprivate let checked: CheckedObject
  fileprivate let verifier: SignedObjectVerifier
  fileprivate let checkedBy: CheckpointVerifierInstance

  public var object: SignedObject { checked.object }
}

private final class CheckpointVerifierInstance: Sendable {}

/// Verifies `roster-checkpoint` objects against the node's current roster (docs/spec/roster.md, "Checkpoints").
/// A checkpoint is signed unattended, by a vault node's identity key alone (or the development key under
/// development trust), so the vault can keep every node within the staleness bounds without a console touch.
/// It conveys freshness, never authority.
public struct RosterCheckpointVerifier: Sendable {
  /// Expiry minus issued-at, at most. The vault issues one every 5 minutes and with every roster.
  public static let maximumLifetime: Int64 = 900

  private let fleetID: UUID
  private let trust: RosterTrust
  private let clock: any VerifyingClock
  private let replayStore: any ReplayStore
  private let instance = CheckpointVerifierInstance()

  public init(fleetID: UUID, trust: RosterTrust, clock: any VerifyingClock, replayStore: any ReplayStore) {
    self.fleetID = fleetID
    self.trust = trust
    self.clock = clock
    self.replayStore = replayStore
  }

  /// ``check(_:current:highestEpochSeen:)`` then commit, recording in the verifier's replay store.
  public func verify(
    _ encoded: Data, current: VerifiedRoster, highestEpochSeen: UInt64
  ) throws(RosterCheckpointRejection) -> VerifiedCheckpoint {
    let checked = try check(encoded, current: current, highestEpochSeen: highestEpochSeen)
    do {
      _ = try checked.verifier.commit(checked.checked)
    } catch {
      throw .object(error)
    }
    return checked.pending
  }

  /// Every check of `encoded` as a checkpoint of `current`, recording nothing.
  public func check(
    _ encoded: Data, current: VerifiedRoster, highestEpochSeen: UInt64
  ) throws(RosterCheckpointRejection) -> CheckedCheckpoint {
    try check(
      encoded, current: current, highestEpochSeen: highestEpochSeen, replay: .notRecorded, time: .atReceipt)
  }

  /// Records a checked checkpoint against replay through `insert`, inside the caller's transaction.
  /// Package-internal for the reason ``SignedObjectVerifier/commit(_:recording:)`` is.
  package func commit(
    _ checked: CheckedCheckpoint,
    recording insert: (ReplayKey, _ retainUntil: Date, _ now: Date) throws -> Bool
  ) throws(RosterCheckpointRejection) -> VerifiedCheckpoint {
    guard checked.checkedBy === instance else { throw .object(.checkedByAnotherVerifier) }
    do {
      _ = try checked.verifier.commit(checked.checked, recording: insert)
    } catch {
      throw .object(error)
    }
    return checked.pending
  }

  /// Verifies a stored checkpoint again against `current` when a node loads its state: every check except the
  /// replay store and the times against the clock. Its age is measured separately. Package-internal, since it
  /// records nothing and asks no replay store.
  package func reverify(
    _ stored: Data, current: VerifiedRoster
  ) throws(RosterCheckpointRejection) -> VerifiedCheckpoint {
    try check(
      stored, current: current, highestEpochSeen: current.document.epoch, replay: .notConsulted, time: .stored
    ).pending
  }

  /// Whether `rejection`, which ``check(_:current:highestEpochSeen:)`` returned for `encoded` as a
  /// checkpoint of `current`, came after the object's signature verified: a key `current` (or the fleet trust)
  /// names signed it. Anyone can send an object refused before that.
  public func refusalFollowsSignatures(
    _ rejection: RosterCheckpointRejection, of encoded: Data, current: VerifiedRoster
  ) -> Bool {
    switch rejection {
    case .trustModeMismatch:
      return false
    case .object(let reason):
      if let follows = reason.followsSignatures { return follows }
      guard let object = try? SignedObject(parsing: encoded) else { return false }
      return SignedObjectVerifier.resolvesEverySigner(
        of: object, in: AuthoritySigners(roster: current, developmentKey: developmentKey))
    default:
      return true
    }
  }

  private var developmentKey: CompositePublicKey? {
    if case .insecureDevelopment(let key) = trust { return key }
    return nil
  }

  private func check(
    _ encoded: Data, current: VerifiedRoster, highestEpochSeen: UInt64, replay: ReplayExpectation,
    time: TimeRule
  ) throws(RosterCheckpointRejection) -> CheckedCheckpoint {
    guard current.acceptedUnderDevelopmentKey == (developmentKey != nil) else { throw .trustModeMismatch }
    let signers = AuthoritySigners(roster: current, developmentKey: developmentKey)
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: fleetID, audiences: [RosterVerifier.audience],
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite),
        maximumLifetimes: [.rosterCheckpoint: Self.maximumLifetime]),
      clock: clock, replayStore: replayStore)
    let checked: CheckedObject
    do {
      checked = try verifier.check(
        encoded, expecting: .rosterCheckpoint, signers: signers, highestEpochSeen: highestEpochSeen,
        presenceMayBeAnotherSigner: false, replay: replay, time: time)
    } catch {
      throw .object(error)
    }
    let header = checked.object.header
    guard signers.isAuthoritySigned(header) else { throw .signersNotAuthorized }
    let body: CheckpointBody
    do {
      body = try StrictJSONBody.decode(CheckpointBody.self, from: checked.object.body)
    } catch {
      throw .body(error)
    }
    guard body.rosterHash.count == 32 else { throw .invalidRosterHash }
    guard header.rosterVersion == current.rosterVersion else { throw .rosterNotCurrent }
    guard body.rosterHash == current.contentHash, header.epoch == current.document.epoch else {
      throw .rosterMismatch
    }
    return CheckedCheckpoint(
      pending: VerifiedCheckpoint(
        rosterVersion: header.rosterVersion, rosterHash: body.rosterHash, epoch: header.epoch,
        issuedAt: header.issuedAt, contentHash: checked.object.contentHash, encoded: encoded,
        acceptedUnderDevelopmentKey: current.acceptedUnderDevelopmentKey),
      checked: checked, verifier: verifier, checkedBy: instance)
  }
}

/// The body of a `roster-checkpoint`: the named roster's content hash, base64.
public struct CheckpointBody: Codable, Equatable, Sendable {
  public var rosterHash: Data

  public init(rosterHash: Data) { self.rosterHash = rosterHash }

  enum CodingKeys: String, CodingKey {
    case rosterHash = "roster_hash"
  }
}

/// The current roster's identities, and the development key under development trust: whom the objects a vault node
/// or the development key signs alone are checked against, checkpoints and the enrollment authority's objects.
package struct AuthoritySigners: SignerDirectory {
  let roster: VerifiedRoster
  let developmentKey: CompositePublicKey?

  package init(roster: VerifiedRoster, developmentKey: CompositePublicKey?) {
    self.roster = roster
    self.developmentKey = developmentKey
  }

  package var rosterVersion: UInt64 { roster.rosterVersion }
  package var rosterContentHash: Data { roster.contentHash }
  package var acceptedUnderDevelopmentKey: Bool { roster.acceptedUnderDevelopmentKey }

  package func entry(for reference: SignerReference) -> DirectoryEntry? {
    guard case .developmentKey = reference else { return roster.entry(for: reference) }
    return developmentKey.map {
      DirectoryEntry(identityKey: $0, presenceKey: nil, isActive: true, expiresAt: nil)
    }
  }

  /// Whether `header` is signed as a checkpoint is: one identity signature and no presence signature, by a vault node
  /// of the roster under production trust, or by the development key under development trust. Its signatures are
  /// already verified against this directory.
  package func isAuthoritySigned(_ header: SignedObjectHeader) -> Bool {
    guard header.presenceSigner == nil else { return false }
    switch (header.signer, developmentKey) {
    case (.developmentKey, .some): return true
    case (.rosterKey(let id), .none): return roster.document.vaultNodes.contains(id)
    default: return false
    }
  }
}

/// The work a node may take, by what it can expose (docs/permissions.md, "Roster staleness").
public enum WorkKind: Sendable {
  /// Work that receives a secret.
  case secretBearing
  case other
}

/// How current a node's roster is: the age of the newest checkpoint naming it. A roster never counts as its
/// own checkpoint, so a node that adopts a roster is stale until a checkpoint for it arrives.
public struct RosterStaleness: Equatable, Sendable {
  /// Seconds, inclusive: the most a checkpoint's age may be for secret-bearing work.
  public static let secretBearingBound: Int64 = 900
  /// Seconds, inclusive: the most a checkpoint's age may be for any other work.
  public static let otherWorkBound: Int64 = 86_400

  /// Issued-at of the newest checkpoint naming the current roster; nil when there is none.
  public let checkpointIssuedAt: Int64?

  /// Counts `checkpoint` only if it names `roster`.
  public init(roster: VerifiedRoster?, checkpoint: VerifiedCheckpoint?) {
    guard let roster, let checkpoint, checkpoint.rosterVersion == roster.rosterVersion,
      checkpoint.rosterHash == roster.contentHash
    else {
      checkpointIssuedAt = nil
      return
    }
    checkpointIssuedAt = checkpoint.issuedAt
  }

  /// Seconds since the checkpoint was issued, never below 0 (the vault's clock may be ahead within the
  /// tolerance); nil without a checkpoint.
  public func age(at now: Int64) -> Int64? {
    checkpointIssuedAt.map { issuedAt in
      let (age, overflow) = now.subtractingReportingOverflow(issuedAt)
      return overflow ? (now > issuedAt ? .max : 0) : max(0, age)
    }
  }

  public func permits(_ work: WorkKind, at now: Int64) -> Bool {
    guard let age = age(at: now) else { return false }
    return age <= bound(for: work)
  }

  public func bound(for work: WorkKind) -> Int64 {
    switch work {
    case .secretBearing: Self.secretBearingBound
    case .other: Self.otherWorkBound
    }
  }
}
