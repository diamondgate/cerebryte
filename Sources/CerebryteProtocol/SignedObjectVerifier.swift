import Foundation

/// Why a signed object was refused. Raw values are stable and suitable as metric labels.
public enum SignedObjectRejection: String, Error, Equatable, Sendable, CaseIterable {
  // Step 1: structure, floors and signatures.
  case malformed = "malformed"
  case unsupportedProtocolVersion = "unsupported_protocol_version"
  case protocolVersionBelowFloor = "protocol_version_below_floor"
  /// The signature slots are not exactly those the protected header lists, in order.
  case signerListMismatch = "signer_list_mismatch"
  case unknownSuite = "unknown_suite"
  case suiteBelowFloor = "suite_below_floor"
  case unexpectedObjectType = "unexpected_object_type"
  /// A presence signature by someone other than the header signer. Only roster verification allows it, for
  /// the console's approval.
  case presenceSignerMismatch = "presence_signer_mismatch"
  case unsupportedSignerReference = "unsupported_signer_reference"
  case developmentSignerNotAccepted = "development_signer_not_accepted"
  case unknownSigner = "unknown_signer"
  case invalidSignature = "invalid_signature"
  case bodyDigestMismatch = "body_digest_mismatch"
  // Step 2: freshness.
  case wrongFleet = "wrong_fleet"
  case wrongAudience = "wrong_audience"
  case staleEpoch = "stale_epoch"
  /// Expiry minus issued-at exceeds the maximum lifetime for the object type.
  case lifetimeTooLong = "lifetime_too_long"
  case notYetValid = "not_yet_valid"
  case expired = "expired"
  case replayed = "replayed"
  case replayStoreUnavailable = "replay_store_unavailable"
  /// ``SignedObjectVerifier/checkRepeat(_:expecting:signers:highestEpochSeen:)`` was given an object the replay
  /// store does not hold: it is no repeat.
  case notRecorded = "not_recorded"
  // Step 3: the signer in the verifier's roster.
  /// The object names a newer roster than the verifier holds: fetch the roster and retry. May be returned
  /// before signatures are checked, so callers rate-limit the fetches it triggers.
  case rosterStale = "roster_stale"
  case signerNotActive = "signer_not_active"
  case signerExpired = "signer_expired"
  // Commit.
  /// ``SignedObjectVerifier/commit(_:)`` was given an object another verifier checked.
  case checkedByAnotherVerifier = "checked_by_another_verifier"
}

extension SignedObjectRejection {
  /// Whether the verifier returns this reason only once every signature has verified over the body it
  /// carries, so a key the verifier's roster names made the object. Nil for ``rosterStale``, which it
  /// returns from either side; ``SignedObjectVerifier/resolvesEverySigner(of:in:)`` tells which.
  public var followsSignatures: Bool? {
    switch self {
    case .malformed, .unsupportedProtocolVersion, .protocolVersionBelowFloor, .signerListMismatch,
      .unknownSuite,
      .suiteBelowFloor, .unexpectedObjectType, .presenceSignerMismatch, .unsupportedSignerReference,
      .developmentSignerNotAccepted, .unknownSigner, .invalidSignature, .bodyDigestMismatch:
      false
    case .rosterStale:
      nil
    case .wrongFleet, .wrongAudience, .staleEpoch, .lifetimeTooLong, .notYetValid, .expired, .replayed,
      .replayStoreUnavailable, .notRecorded, .signerNotActive, .signerExpired, .checkedByAnotherVerifier:
      true
    }
  }
}

/// What a verifier knows about one signer.
public struct DirectoryEntry: Sendable {
  public var identityKey: CompositePublicKey?
  public var presenceKey: CompositePublicKey?
  /// False when suspended or revoked.
  public var isActive: Bool
  /// Unix seconds; the signer is valid through this second.
  public var expiresAt: Int64?

  public init(
    identityKey: CompositePublicKey?, presenceKey: CompositePublicKey?, isActive: Bool, expiresAt: Int64?
  ) {
    self.identityKey = identityKey
    self.presenceKey = presenceKey
    self.isActive = isActive
    self.expiresAt = expiresAt
  }

  func key(for role: SignatureRole) -> CompositePublicKey? {
    switch role {
    case .identity: identityKey
    case .presence: presenceKey
    }
  }
}

/// Resolves signer references, normally from the verifier's current roster (``VerifiedRoster``).
///
/// Implementations must never hold the same public key twice, including one identity's presence key equal
/// to its identity key: the signer and role labels are matched against the protected header, and distinct
/// keys are what make a label select exactly one key.
public protocol SignerDirectory: Sendable {
  /// The roster version the directory reflects.
  var rosterVersion: UInt64 { get }
  /// ``SignedObject/contentHash`` of the roster the directory reflects; empty when there is none yet.
  var rosterContentHash: Data { get }
  /// True when the directory comes from a roster accepted under the development key. Every object verified
  /// against it is marked ``VerifiedObject/acceptedUnderDevelopmentKey``.
  var acceptedUnderDevelopmentKey: Bool { get }
  func entry(for reference: SignerReference) -> DirectoryEntry?
}

/// What the verifier accepts. The suite floor comes from its current roster.
public struct VerifierPolicy: Sendable {
  /// 24 hours, the default job-spec validity (docs/protocol.md).
  public static let defaultMaximumLifetime: Int64 = 86_400

  public var fleetID: UUID
  /// Audiences this verifier answers to; anything else is refused.
  public var audiences: Set<String>
  public var minimumSuite: SignatureSuite
  /// Longest allowed expiry minus issued-at, in seconds, per object type. It also bounds how long the replay
  /// store holds an entry.
  public var maximumLifetimes: [ObjectType: Int64]
  /// Applies to object types not in ``maximumLifetimes``.
  public var defaultMaximumLifetime: Int64

  public init(
    fleetID: UUID, audiences: Set<String>, minimumSuite: SignatureSuite,
    maximumLifetimes: [ObjectType: Int64] = [:], defaultMaximumLifetime: Int64 = Self.defaultMaximumLifetime
  ) {
    self.fleetID = fleetID
    self.audiences = audiences
    self.minimumSuite = minimumSuite
    self.maximumLifetimes = maximumLifetimes
    self.defaultMaximumLifetime = defaultMaximumLifetime
  }

  func maximumLifetime(for type: ObjectType) -> Int64 { maximumLifetimes[type] ?? defaultMaximumLifetime }
}

/// An object that passed every check and was recorded against replay. Permission and grant evaluation are
/// the caller's next step.
public struct VerifiedObject: Sendable {
  public let object: SignedObject
  public let signedBy: [SignatureLabel]
  /// True when a signature is by the development key or the signer directory came from a development roster.
  /// Callers log it on every acceptance.
  public let acceptedUnderDevelopmentKey: Bool
}

/// An object that passed every check but is not yet recorded against replay. Callers with further checks
/// (``RosterVerifier``) run them before ``SignedObjectVerifier/commit(_:)``. Only the verifier that checked it
/// can commit it.
public struct CheckedObject: Sendable {
  public let object: SignedObject
  fileprivate let checkedBy: VerifierInstance
  fileprivate let replayKey: ReplayKey
  fileprivate let retainUntil: Date
  /// The earliest expiry among the signers, if any has one.
  fileprivate let signersExpireAt: Int64?
  /// As ``VerifiedObject/acceptedUnderDevelopmentKey``, for a caller that acts on it before committing.
  public let acceptedUnderDevelopmentKey: Bool
  fileprivate let time: TimeRule
  /// The content hash of the roster the signers were resolved in.
  let rosterContentHash: Data
}

/// An object that passed step 1, structure, floors and every signature, and nothing after it yet. Only the
/// verifier that checked it can carry on with it.
struct SignaturesVerified: Sendable {
  let object: SignedObject
  /// The clock as step 1 read it, which the later steps compare with.
  fileprivate let checkedAt: Date
  /// The signers' entries, in slot order.
  fileprivate let entries: [DirectoryEntry]
  fileprivate let checkedBy: VerifierInstance
}

/// An object the replay store holds that passed every other check again: a repeat, which a caller answers
/// with what the first copy did and never acts on anew. It cannot be committed; a caller that acts on it only
/// after further steps confirms it (``SignedObjectVerifier/confirm(_:)``).
public struct RepeatedObject: Sendable {
  public let object: SignedObject
  fileprivate let checkedBy: VerifierInstance
  /// The earliest expiry among the signers, if any has one.
  fileprivate let signersExpireAt: Int64?
  /// As ``VerifiedObject/acceptedUnderDevelopmentKey``: a caller acting on a repeat logs it too.
  public let acceptedUnderDevelopmentKey: Bool
  /// The content hash of the roster the signers were resolved in.
  let rosterContentHash: Data
}

/// What the replay store must say of an object for it to pass.
enum ReplayExpectation {
  /// Not recorded: a first copy, the default.
  case notRecorded
  /// Recorded: a repeat.
  case recorded
  /// Not asked: a stored object re-verified on load, which the store holds or has let lapse, or a prekey, which a
  /// submitter reads many times.
  case notConsulted
}

/// Which of an object's times are compared with the clock (docs/spec/signed-object.md, "Rosters").
enum TimeRule {
  /// Any object: issued-at and expiry against now, and each signer's expiry against now.
  case atReceipt
  /// A roster, accepted for its place in the chain rather than its age: issued-at against now, no expiry, and
  /// each signer's expiry against the object's issued-at.
  case rosterChain
  /// A stored object re-verified on load: neither issued-at nor expiry against now (it passed both when
  /// accepted, and a clock stepped back must not refuse it), and each signer's expiry against its issued-at.
  case stored
}

/// Identifies one verifier (and its copies), so a checked object cannot be committed to another verifier's
/// replay store under another verifier's policy.
private final class VerifierInstance: Sendable {}

/// Verifies signed objects in the order of docs/spec/signed-object.md: (1) structure, floors and every
/// signature; (2) freshness; (3) the signer's standing in the verifier's roster. Only an object that passes
/// everything is recorded against replay, so an object refused as ``SignedObjectRejection/rosterStale`` is
/// accepted once the verifier catches up.
public struct SignedObjectVerifier: Sendable {
  /// Clock tolerance in seconds, both directions (docs/protocol.md).
  public static let clockTolerance: Int64 = 120

  public let policy: VerifierPolicy
  private let clock: any VerifyingClock
  private let replayStore: any ReplayStore
  private let instance = VerifierInstance()

  public init(policy: VerifierPolicy, clock: any VerifyingClock, replayStore: any ReplayStore) {
    self.policy = policy
    self.clock = clock
    self.replayStore = replayStore
  }

  /// ``check(_:expecting:signers:highestEpochSeen:)`` then ``commit(_:)``.
  ///
  /// - Parameter highestEpochSeen: raise it only from vault-signed rosters, never from other objects.
  public func verify(
    _ encoded: Data, expecting objectType: ObjectType, signers: some SignerDirectory, highestEpochSeen: UInt64
  ) throws(SignedObjectRejection) -> VerifiedObject {
    try commit(check(encoded, expecting: objectType, signers: signers, highestEpochSeen: highestEpochSeen))
  }

  /// Every check, recording nothing.
  public func check(
    _ encoded: Data, expecting objectType: ObjectType, signers: some SignerDirectory, highestEpochSeen: UInt64
  ) throws(SignedObjectRejection) -> CheckedObject {
    try check(
      encoded, expecting: objectType, signers: signers, highestEpochSeen: highestEpochSeen,
      presenceMayBeAnotherSigner: false)
  }

  /// Every check, for an object ``check(_:expecting:signers:highestEpochSeen:)`` refused as
  /// ``SignedObjectRejection/replayed``, except that the replay store must hold it
  /// (``SignedObjectRejection/notRecorded`` otherwise). Each signature, presence included, is verified again, so
  /// a repeat proves exactly what its own bytes prove.
  public func checkRepeat(
    _ encoded: Data, expecting objectType: ObjectType, signers: some SignerDirectory, highestEpochSeen: UInt64
  ) throws(SignedObjectRejection) -> RepeatedObject {
    let checked = try check(
      encoded, expecting: objectType, signers: signers, highestEpochSeen: highestEpochSeen,
      presenceMayBeAnotherSigner: false, replay: .recorded)
    return RepeatedObject(
      object: checked.object, checkedBy: checked.checkedBy, signersExpireAt: checked.signersExpireAt,
      acceptedUnderDevelopmentKey: checked.acceptedUnderDevelopmentKey,
      rosterContentHash: checked.rosterContentHash)
  }

  /// - Parameter presenceMayBeAnotherSigner: true only for roster verification, which then requires the
  ///   presence signer to be a console itself.
  /// - Parameter replay: ``ReplayExpectation/recorded`` only for
  ///   ``checkRepeat(_:expecting:signers:highestEpochSeen:)``; ``ReplayExpectation/notConsulted`` only with
  ///   ``TimeRule/stored``, or for a prekey.
  /// - Parameter time: anything but ``TimeRule/atReceipt`` only for rosters and stored objects of this module.
  func check(
    _ encoded: Data, expecting objectType: ObjectType, signers: some SignerDirectory,
    highestEpochSeen: UInt64,
    presenceMayBeAnotherSigner: Bool, replay: ReplayExpectation = .notRecorded, time: TimeRule = .atReceipt
  ) throws(SignedObjectRejection) -> CheckedObject {
    try checkFreshness(
      checkSignatures(
        encoded, expecting: objectType, signers: signers,
        presenceMayBeAnotherSigner: presenceMayBeAnotherSigner),
      signers: signers, highestEpochSeen: highestEpochSeen, replay: replay, time: time)
  }

  /// Step 1 alone, for a caller with a check of its own between the signatures and freshness. Follow it with
  /// ``checkFreshness(_:signers:highestEpochSeen:replay:time:)`` against the same `signers`.
  func checkSignatures(
    _ encoded: Data, expecting objectType: ObjectType, signers: some SignerDirectory,
    presenceMayBeAnotherSigner: Bool
  ) throws(SignedObjectRejection) -> SignaturesVerified {
    let object = try SignedObject(parsing: encoded)
    let header = object.header
    let checkedAt = clock.now()

    // Step 1. Parsing has checked the structure, version floor and signer list.
    guard SignatureSuite.supported.contains(header.suite) else { throw .unknownSuite }
    guard header.suite >= policy.minimumSuite else { throw .suiteBelowFloor }
    guard header.objectType == objectType else { throw .unexpectedObjectType }
    if let presenceSigner = header.presenceSigner, presenceSigner != header.signer,
      !presenceMayBeAnotherSigner
    {
      throw .presenceSignerMismatch
    }
    let resolved = try object.signatures.map { slot throws(SignedObjectRejection) in
      (slot: slot, signer: try resolve(slot, of: header, in: signers))
    }
    let context = header.objectType.signatureContext(major: header.protocolVersion.major)
    for (slot, (key, _)) in resolved {
      do {
        try key.verify(slot.signature, for: object.signatureInput, context: context)
      } catch {
        throw .invalidSignature
      }
    }
    guard object.bodyMatchesDigest else { throw .bodyDigestMismatch }
    return SignaturesVerified(
      object: object, checkedAt: checkedAt, entries: resolved.map(\.signer.entry), checkedBy: instance)
  }

  /// Steps 2 and 3 of an object whose signatures this verifier's
  /// ``checkSignatures(_:expecting:signers:presenceMayBeAnotherSigner:)`` verified against the same `signers`.
  func checkFreshness(
    _ verified: SignaturesVerified, signers: some SignerDirectory, highestEpochSeen: UInt64,
    replay: ReplayExpectation = .notRecorded, time: TimeRule = .atReceipt
  ) throws(SignedObjectRejection) -> CheckedObject {
    guard verified.checkedBy === instance else { throw .checkedByAnotherVerifier }
    let object = verified.object
    let header = object.header
    let checkedAt = verified.checkedAt
    let now = wholeSeconds(checkedAt)
    // A signer's standing is judged when it signed for objects accepted for their place in a chain.
    let standingAt = time == .atReceipt ? now : header.issuedAt

    // Step 2.
    let replayKey = ReplayKey(signer: header.signer, uniqueID: header.uniqueID)
    guard header.fleetID == policy.fleetID else { throw .wrongFleet }
    guard policy.audiences.contains(header.audience) else { throw .wrongAudience }
    guard header.epoch >= highestEpochSeen else { throw .staleEpoch }
    let (lifetime, overflow) = header.expiresAt.subtractingReportingOverflow(header.issuedAt)
    guard !overflow, lifetime <= policy.maximumLifetime(for: header.objectType) else {
      throw .lifetimeTooLong
    }
    if time != .stored {
      guard header.issuedAt <= plusTolerance(now) else { throw .notYetValid }
    }
    if time == .atReceipt {
      guard now <= header.lastFreshSecond else { throw .expired }
    }
    switch replay {
    case .notRecorded:
      guard try !replayStoreCall({ try replayStore.contains(replayKey, at: checkedAt) }) else {
        throw .replayed
      }
    case .recorded:
      guard try replayStoreCall({ try replayStore.contains(replayKey, at: checkedAt) }) else {
        throw .notRecorded
      }
    case .notConsulted: break
    }

    // Step 3.
    guard header.rosterVersion <= signers.rosterVersion else { throw .rosterStale }
    for entry in verified.entries {
      guard entry.isActive else { throw .signerNotActive }
      if let expiresAt = entry.expiresAt, standingAt > expiresAt { throw .signerExpired }
    }

    return CheckedObject(
      object: object, checkedBy: instance, replayKey: replayKey,
      retainUntil: Date(timeIntervalSince1970: TimeInterval(header.lastFreshSecond)),
      signersExpireAt: verified.entries.compactMap(\.expiresAt).min(),
      acceptedUnderDevelopmentKey: signers.acceptedUnderDevelopmentKey
        || object.signatures.contains { $0.signer == .developmentKey },
      time: time, rosterContentHash: signers.rosterContentHash)
  }

  /// Records the object against replay, atomically. A copy committed first makes this one a replay. The
  /// object's and the signers' expiry are checked again, since time passes between check and commit, except for
  /// a roster, which is accepted for its place in the chain and whose signers were judged at its issued-at.
  public func commit(_ checked: CheckedObject) throws(SignedObjectRejection) -> VerifiedObject {
    try commit(checked) { key, retainUntil, now in
      try replayStore.insert(key, retainUntil: retainUntil, at: now)
    }
  }

  /// ``commit(_:)``, recording through `insert` instead of the verifier's replay store, so a caller can make
  /// the replay record part of its own transaction. `insert` has the contract of ``ReplayStore/insert(_:retainUntil:at:)``
  /// against the same records the verifier's store checks. Package-internal: an `insert` that records nothing
  /// would turn off replay protection, so only this package's stores may supply one.
  package func commit(
    _ checked: CheckedObject, recording insert: (ReplayKey, _ retainUntil: Date, _ now: Date) throws -> Bool
  ) throws(SignedObjectRejection) -> VerifiedObject {
    let committedAt = clock.now()
    if checked.time == .atReceipt {
      try stillValid(
        checked.object, checkedBy: checked.checkedBy, signersExpireAt: checked.signersExpireAt,
        at: committedAt)
    } else {
      guard checked.checkedBy === instance else { throw .checkedByAnotherVerifier }
    }
    guard try replayStoreCall({ try insert(checked.replayKey, checked.retainUntil, committedAt) })
    else { throw .replayed }
    return VerifiedObject(
      object: checked.object, signedBy: checked.object.signatures.map(\.label),
      acceptedUnderDevelopmentKey: checked.acceptedUnderDevelopmentKey)
  }

  /// The checks ``commit(_:)`` makes before recording, for a repeat a caller acts on only after further steps: it
  /// was checked by this verifier, and it and its signers have not expired since. Records nothing, since a repeat
  /// is recorded already.
  public func confirm(_ repeated: RepeatedObject) throws(SignedObjectRejection) {
    try stillValid(
      repeated.object, checkedBy: repeated.checkedBy, signersExpireAt: repeated.signersExpireAt,
      at: clock.now())
  }

  /// Time passes between check and commit, and only the verifier that checked an object knows the roster it was
  /// checked under.
  private func stillValid(
    _ object: SignedObject, checkedBy: VerifierInstance, signersExpireAt: Int64?, at date: Date
  ) throws(SignedObjectRejection) {
    guard checkedBy === instance else { throw .checkedByAnotherVerifier }
    let now = wholeSeconds(date)
    guard now <= object.header.lastFreshSecond else { throw .expired }
    if let signersExpireAt, now > signersExpireAt { throw .signerExpired }
  }

  /// Whether every signature slot of `object` names a key in `signers`. Of an object refused as
  /// ``SignedObjectRejection/rosterStale``, true means the refusal came after its signatures verified.
  static func resolvesEverySigner(of object: SignedObject, in signers: some SignerDirectory) -> Bool {
    object.signatures.allSatisfy { signers.entry(for: $0.signer)?.key(for: $0.role) != nil }
  }

  /// A signer or key missing from a roster older than the one the object names is reported as a stale
  /// roster, not an unknown signer, so the caller fetches the newer roster.
  private func resolve(
    _ slot: SignatureSlot, of header: SignedObjectHeader, in signers: some SignerDirectory
  ) throws(SignedObjectRejection) -> (key: CompositePublicKey, entry: DirectoryEntry) {
    if let entry = signers.entry(for: slot.signer) {
      guard let key = entry.key(for: slot.role) else {
        throw header.rosterVersion > signers.rosterVersion ? .rosterStale : .unknownSigner
      }
      return (key, entry)
    }
    switch slot.signer {
    case .sessionCertificate: throw .unsupportedSignerReference
    case .developmentKey: throw .developmentSignerNotAccepted
    case .rosterKey: throw header.rosterVersion > signers.rosterVersion ? .rosterStale : .unknownSigner
    }
  }

  private func replayStoreCall(_ call: () throws -> Bool) throws(SignedObjectRejection) -> Bool {
    do {
      return try call()
    } catch {
      throw .replayStoreUnavailable
    }
  }
}

/// The clock floored to whole Unix seconds, the resolution of every timestamp it is compared with. Values
/// outside Int64 saturate; a NaN clock reads as the earliest time, so nothing is yet valid.
public func wholeSeconds(_ date: Date) -> Int64 {
  let seconds = date.timeIntervalSince1970.rounded(.down)
  guard !seconds.isNaN else { return .min }
  guard seconds < 0x1p63 else { return .max }
  guard seconds >= -0x1p63 else { return .min }
  return Int64(seconds)
}

/// The clock floored to whole Unix milliseconds, within the whole second ``wholeSeconds(_:)`` floors it to, so a
/// body's time in milliseconds agrees with its header's in seconds when both are read from one date. Values outside
/// Int64 saturate, and a NaN clock reads as the earliest time, as for whole seconds.
public func wholeMilliseconds(_ date: Date) -> Int64 {
  let seconds = wholeSeconds(date)
  guard (Int64.min / 1_000...Int64.max / 1_000 - 1).contains(seconds) else {
    return seconds < 0 ? .min : .max
  }
  let fraction = (date.timeIntervalSince1970 - Double(seconds)) * 1_000
  return seconds * 1_000 + min(999, max(0, Int64(fraction.rounded(.down))))
}

/// Unix milliseconds floored to whole seconds.
public func wholeSeconds(milliseconds: Int64) -> Int64 {
  let (quotient, remainder) = milliseconds.quotientAndRemainder(dividingBy: 1_000)
  return remainder < 0 ? quotient - 1 : quotient
}

extension SignedObjectHeader {
  /// Why the object is outside its validity at `now`, widened by the clock tolerance on either side, as checks at
  /// receipt refuse it: `notYetValid` or `expired`. Nil within it.
  public func validityRejection(at now: Int64) -> SignedObjectRejection? {
    guard issuedAt <= plusTolerance(now) else { return .notYetValid }
    guard now <= lastFreshSecond else { return .expired }
    return nil
  }

  /// The last whole second at which the object passes the expiry check at receipt. Its replay record is held
  /// through that same second, so the two cannot drift apart.
  package var lastFreshSecond: Int64 { Self.lastFreshSecond(expiringAt: expiresAt) }

  /// ``lastFreshSecond`` of an object expiring at `expiresAt`, for callers that keep only its expiry.
  package static func lastFreshSecond(expiringAt expiresAt: Int64) -> Int64 { plusTolerance(expiresAt) }
}

/// Adds the clock tolerance, saturating instead of overflowing.
private func plusTolerance(_ seconds: Int64) -> Int64 {
  let (sum, overflow) = seconds.addingReportingOverflow(SignedObjectVerifier.clockTolerance)
  return overflow ? .max : sum
}
