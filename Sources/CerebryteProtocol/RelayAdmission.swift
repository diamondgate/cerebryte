import Foundation

/// The `relay-admission` record (docs/spec/relay.md, "Admission"): the vault's list of the identities the fleet's
/// relay admits, signed as a checkpoint is. It is exactly the projection of the roster it names, so it conveys whom
/// to admit, never authority: every verifier still checks each object against its own roster.
public enum RelayAdmission {
  /// Expiry minus issued-at, at most.
  public static let maximumLifetime: Int64 = 86_400
  /// Entries in a body, at most; also the most identities a roster may mark, so a projection always fits.
  public static let maximumIdentities = 256
  /// Bytes of the body, at most; the signed object around it is larger.
  public static let maximumBodySize = 1 << 20

  /// The audience of a record for the relay the roster's `relay` record names.
  public static func audience(relayID: String) -> String { "relay:\(relayID)" }

  /// The body a record issued at `issuedAt` (Unix seconds) carries for `roster`: every identity with a relay mark
  /// that is active and not past its expiry at that time, as its id, identity key and mark without `serve`, sorted by
  /// id bytes. An identity marked `serve` alone is not listed. Empty when there is none.
  public static func projection(of roster: RosterDocument, at issuedAt: Int64) -> Body {
    let identities = roster.identities.compactMap { identity -> Entry? in
      guard let mark = identity.relay, identity.isActive(at: issuedAt) else { return nil }
      let uses = mark.filter(\.isAdmitted)
      guard !uses.isEmpty else { return nil }
      return Entry(id: identity.id, identityKey: identity.identityKey.publicKey, uses: uses)
    }
    return Body(identities: identities.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) })
  }

  /// The body: strict I-JSON with exactly this member.
  public struct Body: Codable, Equatable, Sendable {
    public var identities: [Entry]

    public init(identities: [Entry]) { self.identities = identities }
  }

  /// One admitted identity: exactly these members, and nothing else from the roster. Ids are compared as bytes once
  /// each is checked as a token, which is ASCII, so `String` equality is byte equality.
  public struct Entry: Codable, Equatable, Sendable {
    public var id: String
    /// The bare RFC 10073 composite public key, 2017 bytes, without the roster's protection record.
    public var identityKey: Data
    /// The identity's relay mark, as the roster has it, without `serve`.
    public var uses: [RelayUse]

    public init(id: String, identityKey: Data, uses: [RelayUse]) {
      self.id = id
      self.identityKey = identityKey
      self.uses = uses
    }

    enum CodingKeys: String, CodingKey {
      case id
      case identityKey = "identity_key"
      case uses
    }
  }
}

extension RelayUse {
  /// Whether a relay admits an identity for this use: every use but `serve`. A gateway never signs in to a relay;
  /// the coordinator alone reads `serve`, from its own roster.
  fileprivate var isAdmitted: Bool { self != .serve }
}

/// Why a relay admission was refused. ``reason`` is a stable string suitable as a metric label.
public enum RelayAdmissionRejection: Error, Equatable, Sendable {
  /// The signed object itself failed verification. A record naming a newer roster than the holder's is
  /// ``SignedObjectRejection/rosterStale``, whatever else it fails once its signatures verified and its signers are
  /// in the holder's roster.
  case object(SignedObjectRejection)
  /// The current roster was accepted under the other trust mode.
  case trustModeMismatch
  /// The current roster has no `relay` record, so no record has an audience.
  case noRelay
  /// Production: not one identity signature by a vault node of the current roster. Development: not the
  /// development key alone.
  case signersNotAuthorized
  /// The body is over ``RelayAdmission/maximumBodySize``.
  case bodyTooLarge
  /// The body is not strict I-JSON for a record.
  case body(StrictJSONBodyError)
  /// More than ``RelayAdmission/maximumIdentities`` entries.
  case tooManyIdentities
  /// An entry's id is not a token.
  case invalidName
  /// Two entries have the same id.
  case duplicateName
  /// An entry's id does not follow the one before it in byte order.
  case identitiesNotSorted
  /// An entry's `identity_key` is not a composite public key.
  case malformedKey
  /// An entry's `uses` is empty, out of order, repeats a use or lists `serve`.
  case invalidRelayUse
  /// The record names an older roster than the holder's current one, whatever else it fails once its signatures
  /// verified.
  case rosterNotCurrent
  /// The record names the current roster's version under another epoch.
  case rosterMismatch
  /// The list is not the projection of the current roster at the record's issued-at.
  case admissionMismatch
  /// The record has the held record's roster version and issued-at, with another content hash.
  case admissionConflict
  /// The record is ordered below the held one.
  case staleAdmission

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .trustModeMismatch: "trust_mode_mismatch"
    case .noRelay: "no_relay"
    case .signersNotAuthorized: "signers_not_authorized"
    case .bodyTooLarge: "body_too_large"
    case .body(let error): error.rawValue
    case .tooManyIdentities: "too_many_identities"
    case .invalidName: "invalid_name"
    case .duplicateName: "duplicate_name"
    case .identitiesNotSorted: "identities_not_sorted"
    case .malformedKey: "malformed_key"
    case .invalidRelayUse: "invalid_relay_use"
    case .rosterNotCurrent: "roster_not_current"
    case .rosterMismatch: "roster_mismatch"
    case .admissionMismatch: "admission_mismatch"
    case .admissionConflict: "admission_conflict"
    case .staleAdmission: "stale_admission"
    }
  }
}

/// How a record stands against the one a holder keeps, by the roster version it names, then its issued-at.
public enum RelayAdmissionOrder: Equatable, Sendable {
  /// Above the held record, or nothing is held: it replaces the held record.
  case newer
  /// The held pair and the held content hash: it changes nothing.
  case `repeat`
  /// The held pair with another content hash.
  case conflict
  /// Below the held record.
  case older
}

/// A record that passed verification: at ``issuedAt`` the vault admitted ``identities`` to the relay.
public struct VerifiedRelayAdmission: Equatable, Sendable {
  public let rosterVersion: UInt64
  public let epoch: UInt64
  /// Unix seconds.
  public let issuedAt: Int64
  public let identities: [RelayAdmission.Entry]
  public let contentHash: Data
  /// The signed object exactly as verified.
  public let encoded: Data
  public let acceptedUnderDevelopmentKey: Bool

  /// How this record stands against `held`. Signature bytes are never compared, so a copy with other signature
  /// bytes is a repeat.
  public func order(againstHeld held: VerifiedRelayAdmission?) -> RelayAdmissionOrder {
    guard let held else { return .newer }
    let pair = (rosterVersion, issuedAt)
    let heldPair = (held.rosterVersion, held.issuedAt)
    if pair > heldPair { return .newer }
    if pair < heldPair { return .older }
    return contentHash == held.contentHash ? .repeat : .conflict
  }
}

/// A record that passed every check but is not yet recorded against replay. Only the verifier that checked it can
/// commit it.
public struct CheckedRelayAdmission: Sendable {
  fileprivate let pending: VerifiedRelayAdmission
  fileprivate let checked: CheckedObject
  fileprivate let verifier: SignedObjectVerifier
  fileprivate let checkedBy: RelayAdmissionVerifierInstance

  public var object: SignedObject { checked.object }
}

private final class RelayAdmissionVerifierInstance: Sendable {}

/// Verifies `relay-admission` records against the holder's current roster and the record it holds
/// (docs/spec/relay.md, "Admission"), in the spec's order.
public struct RelayAdmissionVerifier: Sendable {
  private let fleetID: UUID
  private let trust: RosterTrust
  private let clock: any VerifyingClock
  private let replayStore: any ReplayStore
  private let instance = RelayAdmissionVerifierInstance()

  public init(fleetID: UUID, trust: RosterTrust, clock: any VerifyingClock, replayStore: any ReplayStore) {
    self.fleetID = fleetID
    self.trust = trust
    self.clock = clock
    self.replayStore = replayStore
  }

  /// Every check of `encoded` as a first copy against `current` and the record held, recording nothing. A record
  /// with the held content is a copy the replay store holds, refused as ``SignedObjectRejection/replayed``; see
  /// ``checkRepeat(_:current:highestEpochSeen:held:)``.
  public func check(
    _ encoded: Data, current: VerifiedRoster, highestEpochSeen: UInt64, held: VerifiedRelayAdmission?
  ) throws(RelayAdmissionRejection) -> CheckedRelayAdmission {
    let checked = try check(
      encoded, current: current, highestEpochSeen: highestEpochSeen, replay: .notRecorded, time: .atReceipt)
    switch checked.pending.order(againstHeld: held) {
    case .newer: return checked
    case .repeat: throw .object(.replayed)
    case .conflict: throw .admissionConflict
    case .older: throw .staleAdmission
    }
  }

  /// Every check of a record ``check(_:current:highestEpochSeen:held:)`` refused as
  /// ``SignedObjectRejection/replayed``, except that the replay store must hold it: a repeat of the held record,
  /// which changes nothing. A recorded copy of a record no longer held stays refused as replayed.
  public func checkRepeat(
    _ encoded: Data, current: VerifiedRoster, highestEpochSeen: UInt64, held: VerifiedRelayAdmission?
  ) throws(RelayAdmissionRejection) -> VerifiedRelayAdmission {
    let repeated = try check(
      encoded, current: current, highestEpochSeen: highestEpochSeen, replay: .recorded, time: .atReceipt
    ).pending
    switch repeated.order(againstHeld: held) {
    case .repeat: return repeated
    case .newer: throw .object(.replayed)
    case .conflict: throw .admissionConflict
    case .older: throw .staleAdmission
    }
  }

  /// Records a checked record against replay in the verifier's replay store. It checks nothing against the held
  /// record: another record may have been kept since the check, so the caller must call
  /// ``VerifiedRelayAdmission/order(againstHeld:)`` on the result again, against the record held as read inside the
  /// transaction that commits, and keep it only when that is ``RelayAdmissionOrder/newer``.
  public func commit(
    _ checked: CheckedRelayAdmission
  ) throws(RelayAdmissionRejection) -> VerifiedRelayAdmission {
    try commit(checked) { key, retainUntil, now in
      try replayStore.insert(key, retainUntil: retainUntil, at: now)
    }
  }

  /// Records a checked record against replay through `insert`, inside the caller's transaction, which must order the
  /// result against the held record again as ``commit(_:)`` says. Package-internal for the reason
  /// ``SignedObjectVerifier/commit(_:recording:)`` is.
  package func commit(
    _ checked: CheckedRelayAdmission,
    recording insert: (ReplayKey, _ retainUntil: Date, _ now: Date) throws -> Bool
  ) throws(RelayAdmissionRejection) -> VerifiedRelayAdmission {
    guard checked.checkedBy === instance else { throw .object(.checkedByAnotherVerifier) }
    do {
      _ = try checked.verifier.commit(checked.checked, recording: insert)
    } catch {
      throw .object(error)
    }
    return checked.pending
  }

  /// Verifies a stored record again against `current` when its holder loads its state: every check except the
  /// replay store, the times against the clock and the held record, which it is. Package-internal, since it records
  /// nothing and asks no replay store.
  package func reverify(
    _ stored: Data, current: VerifiedRoster
  ) throws(RelayAdmissionRejection) -> VerifiedRelayAdmission {
    try check(
      stored, current: current, highestEpochSeen: current.document.epoch, replay: .notConsulted, time: .stored
    ).pending
  }

  /// Whether `rejection`, which ``check(_:current:highestEpochSeen:held:)`` or
  /// ``checkRepeat(_:current:highestEpochSeen:held:)`` returned for `encoded` against `current`, came after the
  /// object's signature verified: a key `current` (or the fleet trust) names signed it. Anyone can send an object
  /// refused before that.
  public func refusalFollowsSignatures(
    _ rejection: RelayAdmissionRejection, of encoded: Data, current: VerifiedRoster
  ) -> Bool {
    switch rejection {
    case .trustModeMismatch, .noRelay:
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

  /// Whether `rejection`, returned for `encoded` against `current`, raises an alert: it came after the signatures
  /// verified (``refusalFollowsSignatures(_:of:current:)``), so a key the roster names made the record, and the record
  /// cannot be a copy of a genuine one, which anyone holding one can send. A record naming an older roster, one ordered
  /// below the held record, and a repeat whose replay record is missing raise none. An expired, replayed or stale-epoch
  /// record, or one whose signer has expired since, raises none when it is signed as the current roster's records are
  /// (by one of its vault nodes alone, or the development key alone under development trust) and names that roster's
  /// epoch.
  public func raisesAlert(
    _ rejection: RelayAdmissionRejection, of encoded: Data, current: VerifiedRoster
  ) -> Bool {
    guard refusalFollowsSignatures(rejection, of: encoded, current: current) else { return false }
    let signers = AuthoritySigners(roster: current, developmentKey: developmentKey)
    switch rejection {
    case .rosterNotCurrent, .staleAdmission, .object(.notRecorded):
      return false
    case .object(.replayed), .object(.expired), .object(.staleEpoch), .object(.signerExpired):
      guard let header = try? SignedObject(parsing: encoded).header else { return true }
      return !signers.isAuthoritySigned(header) || header.epoch != current.document.epoch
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
  ) throws(RelayAdmissionRejection) -> CheckedRelayAdmission {
    guard current.acceptedUnderDevelopmentKey == (developmentKey != nil) else { throw .trustModeMismatch }
    guard let relay = current.document.relay else { throw .noRelay }
    let signers = AuthoritySigners(roster: current, developmentKey: developmentKey)
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: fleetID, audiences: [RelayAdmission.audience(relayID: relay.id)],
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite),
        maximumLifetimes: [.relayAdmission: RelayAdmission.maximumLifetime]),
      clock: clock, replayStore: replayStore)
    let checked: CheckedObject
    do {
      checked = try verifier.check(
        encoded, expecting: .relayAdmission, signers: signers, highestEpochSeen: highestEpochSeen,
        presenceMayBeAnotherSigner: false, replay: replay, time: time)
    } catch {
      throw Self.namingRoster(error, of: encoded, current: current, signers: signers)
    }
    let header = checked.object.header
    // A newer version is refused as roster_stale by the signed-object checks.
    guard header.rosterVersion == current.rosterVersion else { throw .rosterNotCurrent }
    guard signers.isAuthoritySigned(header) else { throw .signersNotAuthorized }
    let body = try Self.decode(checked.object.body)
    guard header.epoch == current.document.epoch else { throw .rosterMismatch }
    guard body == RelayAdmission.projection(of: current.document, at: header.issuedAt) else {
      throw .admissionMismatch
    }
    return CheckedRelayAdmission(
      pending: VerifiedRelayAdmission(
        rosterVersion: header.rosterVersion, epoch: header.epoch, issuedAt: header.issuedAt,
        identities: body.identities, contentHash: checked.object.contentHash, encoded: encoded,
        acceptedUnderDevelopmentKey: current.acceptedUnderDevelopmentKey),
      checked: checked, verifier: verifier, checkedBy: instance)
  }

  /// `rejection`, or, once the signatures of a record naming another roster than `current` verified, the roster it
  /// names: older is `roster_not_current`, newer `roster_stale`. A genuine record of another roster fails for what
  /// changed between the two (the relay id in its audience, its signer's standing), and is refused for being a copy
  /// of an older one, or early.
  private static func namingRoster(
    _ rejection: SignedObjectRejection, of encoded: Data, current: VerifiedRoster, signers: AuthoritySigners
  ) -> RelayAdmissionRejection {
    guard let object = try? SignedObject(parsing: encoded),
      object.header.rosterVersion != current.rosterVersion,
      rejection.followsSignatures ?? SignedObjectVerifier.resolvesEverySigner(of: object, in: signers)
    else { return .object(rejection) }
    return object.header.rosterVersion < current.rosterVersion ? .rosterNotCurrent : .object(.rosterStale)
  }

  /// The body's size, then strict I-JSON, then the entry count, then each entry in order: its id, its place after
  /// the one before, its key and its uses.
  private static func decode(_ encoded: Data) throws(RelayAdmissionRejection) -> RelayAdmission.Body {
    guard encoded.count <= RelayAdmission.maximumBodySize else { throw .bodyTooLarge }
    let body: RelayAdmission.Body
    do {
      body = try StrictJSONBody.decode(RelayAdmission.Body.self, from: encoded)
    } catch {
      throw .body(error)
    }
    guard body.identities.count <= RelayAdmission.maximumIdentities else { throw .tooManyIdentities }
    var previous: [UInt8]?
    for entry in body.identities {
      let id = Array(entry.id.utf8)
      guard Token.isValid(Data(id)) else { throw .invalidName }
      if let previous {
        guard previous != id else { throw .duplicateName }
        guard previous.lexicographicallyPrecedes(id) else { throw .identitiesNotSorted }
      }
      previous = id
      guard (try? CompositePublicKey(rawRepresentation: entry.identityKey)) != nil else {
        throw .malformedKey
      }
      guard !entry.uses.isEmpty, entry.uses.allSatisfy(\.isAdmitted),
        entry.uses == RelayUse.allCases.filter(entry.uses.contains)
      else {
        throw .invalidRelayUse
      }
    }
    return body
  }
}
