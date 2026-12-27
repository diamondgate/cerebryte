import CerebryteProtocol
import Crypto
import Foundation
import Synchronization

/// Why the authority refused an operation. ``reason`` is a stable string suitable as a metric label.
public enum EnrollmentAuthorityError: Error, Equatable, Sendable {
  /// The signer does not fit the fleet trust: the development key under development trust, or a vault node with a
  /// console under production trust with a genesis anchor.
  case signerNotAuthority
  /// The prekey's lifetime is not between one second and ``AuthorityPrekey/maximumLifetime``.
  case invalidLifetime
  /// The object given to restore a prekey is not this authority's own `enrollment-prekey` for that key, still
  /// valid: the reason the device's check gives, or `invalid_public_key` for another key.
  case invalidPrekey(AuthorityRejection)
  /// The grant does not fit the chain's head: an id not a token or with a `:`, an unknown role or superseded
  /// identity, caps or a vault role on the wrong kind, or an identity that cannot hold the superseded one's relay
  /// marks.
  case invalidGrant
  /// The grant's id is one of ``RosterIdentity/reservedIDs``, which no roster gives an identity.
  case reservedName
  case bundle(EnrollmentBundleError)
  /// No token with the envelope's id was issued.
  case noOpenToken
  /// The token was spent by an earlier request.
  case tokenUsed
  case tokenExpired
  /// A request with this id is already held.
  case duplicateRequest
  /// The request was refused by the checks of ``ReceivedEnrollment``.
  case request(EnrollmentRequestRejection)
  case unknownRequest
  /// The request was already approved or denied.
  case requestNotPending
  /// The token's lifetime, which bounds the request's, has passed.
  case requestExpired
  /// The typed words are not the last two groups of the request's fingerprint.
  case fingerprintMismatch
  /// The typed words were wrong ``EnrollmentAuthority/fingerprintAttempts`` times: the request is refused.
  case fingerprintAttemptsExhausted
  /// The approved grant is not the token's or a narrowing of it.
  case wideningRefused
  /// The request was confirmed remotely or holds a software key, and the grant goes above what that allows.
  case ceilingExceeded
  /// The roster changed since the token was issued: the superseded identity is gone, or holds a relay mark the
  /// grant cannot carry.
  case staleGrant
  /// An identity, or the relay, of some roster of the chain held the id: an id is never used twice.
  case idReused
  /// The chain does not run from the first roster, each roster naming the one before by its content hash, or, when
  /// approving, does not hold the roster the token was issued under.
  case chainNotHeld
  /// The next roster failed the checks every node applies.
  case roster(RosterRejection)
  case signingFailed
  case sealingFailed
  /// The response would be larger than ``EnrollmentResponse/maximumCount``.
  case responseTooLarge
  /// The refusals the ledger keeps at most are not within ``EnrollmentAuthority/maximumRefusalsRange``.
  case invalidMaximumRefusals

  public var reason: String {
    switch self {
    case .signerNotAuthority: "signer_not_authority"
    case .invalidLifetime: "invalid_lifetime"
    case .invalidPrekey(let rejection): rejection.reason
    case .invalidGrant: "invalid_grant"
    case .reservedName: "reserved_name"
    case .bundle(let error): error.rawValue
    case .noOpenToken: "no_open_token"
    case .tokenUsed: "token_used"
    case .tokenExpired: "token_expired"
    case .duplicateRequest: "duplicate_request"
    case .request(let rejection): rejection.reason
    case .unknownRequest: "unknown_request"
    case .requestNotPending: "request_not_pending"
    case .requestExpired: "request_expired"
    case .fingerprintMismatch: "fingerprint_mismatch"
    case .fingerprintAttemptsExhausted: "fingerprint_attempts_exhausted"
    case .wideningRefused: "widening_refused"
    case .ceilingExceeded: "ceiling_exceeded"
    case .staleGrant: "stale_grant"
    case .idReused: "id_reused"
    case .chainNotHeld: "chain_not_held"
    case .roster(let rejection): rejection.reason
    case .signingFailed: "signing_failed"
    case .sealingFailed: "sealing_failed"
    case .responseTooLarge: "response_too_large"
    case .invalidMaximumRefusals: "invalid_maximum_refusals"
    }
  }
}

/// The keys an authority signs with: the development key alone, or a vault node's identity key with its console's
/// presence key. In production each signature is the approval at the console; the library is given the signers and
/// never drives that approval itself.
public struct EnrollmentSigner: Sendable {
  let reference: SignerReference
  let identityKey: any CompositeSigningKey
  let console: (id: String, presenceKey: any CompositeSigningKey)?

  public static func development(_ key: any CompositeSigningKey) -> EnrollmentSigner {
    EnrollmentSigner(reference: .developmentKey, identityKey: key, console: nil)
  }

  public static func vaultNode(
    _ id: String, identityKey: any CompositeSigningKey, console: String,
    consolePresenceKey: any CompositeSigningKey
  ) -> EnrollmentSigner {
    EnrollmentSigner(
      reference: .rosterKey(id), identityKey: identityKey, console: (console, consolePresenceKey))
  }
}

/// A request that opened and passed its checks, as the operator approves it: what the token grants, what the device
/// asks for and how its keys are held, and the half of the fingerprint the authority shows.
public struct PendingApproval: Sendable {
  public let requestID: UUID
  /// The token's grant: the most approval may give.
  public let grant: EnrollmentGrant
  public let claim: EnrollmentClaim
  public let replacement: ReceivedEnrollment.Replacement?
  /// The first two groups of the fingerprint, to show the operator; never the last two, which the operator types
  /// from the device.
  public let fingerprint: AuthorityFingerprint
  /// Whether the ceiling for a remote confirmation or a software key applies.
  public let ceilingApplies: Bool
}

/// An approved enrollment: the roster that adds the identity, a checkpoint of it, and the response for the device.
public struct EnrollmentApproval: Sendable {
  public let roster: VerifiedRoster
  public let checkpoint: Data
  /// A signed `enrollment-response`.
  public let response: Data
}

/// The authority's side of enrollment (docs/spec/enrollment.md): it issues tokens, receives requests, and approves
/// one into the next roster. What it remembers is its ``ledger``, which the caller stores; copies of an authority
/// share one ledger, and each operation on it is whole, so one token is spent once.
public final class EnrollmentAuthority: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  static let rosterLifetime: Int64 = 3600
  static let checkpointLifetime: Int64 = 300
  /// Wrong words a request may be given, the last of them refusing it.
  public static let fingerprintAttempts = 3
  /// The refusals the ledger keeps at most, unless the authority is given another maximum.
  public static let defaultMaximumRefusals = 1_024
  /// The maximums of refusals an authority takes. A router offers a request only under a slot the authority opened,
  /// so the refusals kept are bounded by the tokens issued within a token's lifetime, unless the router sends what
  /// does not parse.
  public static let maximumRefusalsRange = 16...16_384

  private struct HeldPrekey: Sendable {
    let key: PrekeyPrivateKey
    /// Unix seconds: the last second it opens a request.
    let expiresAt: Int64
  }

  private struct State: Sendable {
    var ledger: EnrollmentLedger
    /// The private keys of the prekeys it published or restored, by prekey id, which open requests sealed to them.
    /// Not in the ledger.
    var prekeys: [UUID: HeldPrekey] = [:]
    /// Refusals dropped from the ledger at the maximum since this authority started.
    var refusalsDropped = 0
  }

  private let trust: FleetTrust
  private let responseTrust: ResponseTrust
  private let signer: EnrollmentSigner
  private let clock: any VerifyingClock & SigningClock
  private let state: Mutex<State>
  private let maximumResponseCount: Int
  private let maximumRefusals: Int

  /// - Parameters:
  ///   - ledger: what an earlier authority stored, or an empty one.
  ///   - maximumRefusals: the refusals the ledger keeps at most, within ``maximumRefusalsRange``. Past it, each
  ///     refusal drops the oldest kept, which a router may then offer, and the authority refuse, again.
  public convenience init(
    trust: FleetTrust, signer: EnrollmentSigner, clock: any VerifyingClock & SigningClock,
    ledger: EnrollmentLedger = EnrollmentLedger(), maximumRefusals: Int = defaultMaximumRefusals
  ) throws(EnrollmentAuthorityError) {
    try self.init(
      trust: trust, signer: signer, clock: clock, ledger: ledger,
      maximumResponseCount: EnrollmentResponse.maximumCount, maximumRefusals: maximumRefusals)
  }

  init(
    trust: FleetTrust, signer: EnrollmentSigner, clock: any VerifyingClock & SigningClock,
    ledger: EnrollmentLedger,
    maximumResponseCount: Int, maximumRefusals: Int = defaultMaximumRefusals
  ) throws(EnrollmentAuthorityError) {
    guard Self.maximumRefusalsRange.contains(maximumRefusals) else { throw .invalidMaximumRefusals }
    guard let responseTrust = ResponseTrust(trust) else { throw .signerNotAuthority }
    switch (trust.rosters, signer.reference, signer.console) {
    case (.insecureDevelopment(let key), .developmentKey, nil)
    where key.rawRepresentation == signer.identityKey.publicKey.rawRepresentation:
      break
    case (.production, .rosterKey, .some):
      break
    default:
      throw .signerNotAuthority
    }
    self.trust = trust
    self.responseTrust = responseTrust
    self.signer = signer
    self.clock = clock
    state = Mutex(State(ledger: ledger))
    self.maximumResponseCount = maximumResponseCount
    self.maximumRefusals = maximumRefusals
  }

  public var description: String { "EnrollmentAuthority(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }

  private var now: Int64 { wholeSeconds(clock.now()) }

  /// The ledger as it stands, to store after every operation that changes it, including a `receive` or `approve` that
  /// throws: a refusal can spend a token or count wrong words.
  public var ledger: EnrollmentLedger { state.withLock { $0.ledger } }

  /// The grant of the token `tokenID` names, while the ledger holds the token: what a request under it must claim.
  public func grant(ofToken tokenID: UUID) -> EnrollmentGrant? {
    state.withLock { state in state.ledger.tokens.first { $0.id == tokenID }?.grant }
  }

  /// Removes every token whose lifetime has passed, and the requests received under it, every refusal past its
  /// expiry, and drops every prekey past its expiry. Returns how many were removed.
  public func sweep() -> Int {
    let now = now
    return state.withLock { state in
      let before = state.prekeys.count
      state.prekeys = state.prekeys.filter { now <= $0.value.expiresAt }
      return state.ledger.sweep(at: now) + before - state.prekeys.count
    }
  }

  // MARK: Prekey

  /// Signs an `enrollment-prekey` for `key` and keeps the key, until the object expires, to open requests sealed to
  /// it. The key is not in the ledger: its owner keeps it, with the object, for ``restorePrekey(_:published:)``.
  public func publishPrekey(
    _ key: PrekeyPrivateKey, lifetime: Int64 = AuthorityPrekey.maximumLifetime, current: VerifiedRoster
  ) throws(EnrollmentAuthorityError) -> Data {
    guard (1...AuthorityPrekey.maximumLifetime).contains(lifetime) else { throw .invalidLifetime }
    let body = EnrollmentPrekeyBody(
      publicKey: key.publicKeyRepresentation, console: signer.console?.id,
      consolePresenceKey: signer.console?.presenceKey.publicKey.rawRepresentation)
    let encoded = try sign(
      .enrollmentPrekey, body: encode(body), lifetime: lifetime, audience: AuthorityPrekey.audience,
      after: current)
    state.withLock { state in
      state.prekeys[encoded.uniqueID] = HeldPrekey(key: key, expiresAt: encoded.expiresAt)
      state.ledger.notePublished(encoded.uniqueID, expiresAt: encoded.expiresAt)
    }
    return encoded.data
  }

  /// Takes back a prekey this authority published, as a new process does from what its owner stored: `published`
  /// must be this authority's own `enrollment-prekey` for `key`, passing every check a device applies, and not
  /// expired. The key then opens requests under that object's id until it expires.
  public func restorePrekey(_ key: PrekeyPrivateKey, published: Data) throws(EnrollmentAuthorityError) {
    let verified: VerifiedAuthority
    do {
      verified = try AuthorityPrekey.verify(
        published, key: signer.identityKey.publicKey, fleetID: trust.fleetID, clock: clock)
    } catch {
      throw .invalidPrekey(error)
    }
    guard verified.signer == signer.reference else { throw .invalidPrekey(.signersNotAuthorized) }
    guard verified.console == signer.console?.id,
      verified.consolePresenceKey?.rawRepresentation
        == signer.console?.presenceKey.publicKey.rawRepresentation
    else { throw .invalidPrekey(.invalidConsole) }
    guard verified.publicKey == key.publicKeyRepresentation else { throw .invalidPrekey(.invalidPublicKey) }
    state.withLock { state in
      state.prekeys[verified.prekeyID] = HeldPrekey(key: key, expiresAt: verified.expiresAt)
      state.ledger.notePublished(verified.prekeyID, expiresAt: verified.expiresAt)
    }
  }

  // MARK: Tokens

  /// Issues a token for `grant` and returns its bundle. `chain` is every roster from the first: the grant must fit
  /// its head and use an id none of them held.
  public func issue(
    _ grant: EnrollmentGrant, addressHint: String, chain: [VerifiedRoster]
  ) throws(EnrollmentAuthorityError) -> EnrollmentBundle {
    let head = try Self.head(of: chain)
    guard Self.fits(grant, head.document) else { throw .invalidGrant }
    guard !RosterIdentity.reservedIDs.contains(grant.id) else { throw .reservedName }
    guard !Self.anyRoster(of: chain, holds: grant.id) else { throw .idReused }
    let token = EnrollmentToken()
    let bundle: EnrollmentBundle
    do {
      bundle = try EnrollmentBundle(
        fleetID: trust.fleetID, authorityKey: signer.identityKey.publicKey, token: token,
        addressHint: addressHint)
    } catch {
      throw .bundle(error)
    }
    let entry = EnrollmentLedger.Token(
      id: token.id, hash: token.hash, grant: grant, rosterVersion: head.rosterVersion,
      rosterHash: head.contentHash,
      expiresAt: now + EnrollmentToken.lifetime, isOpen: true)
    state.withLock { $0.ledger.tokens.append(entry) }
    return bundle
  }

  /// Signs the `enrollment-token` that opens the request slot of an open token this authority issued, at the
  /// coordinator, until the token expires. Only the token's public id is in it.
  public func announce(_ tokenID: UUID, current: VerifiedRoster) throws(EnrollmentAuthorityError) -> Data {
    let now = now
    guard let token = ledger.tokens.first(where: { $0.id == tokenID }) else { throw .noOpenToken }
    guard token.isOpen else { throw .tokenUsed }
    // A slot opened at the token's last second would close before any request reached it.
    guard now < token.expiresAt else { throw .tokenExpired }
    // Issued at the same second the lifetime is counted from, so the slot closes at the token's expiry.
    return try sign(
      .enrollmentToken, body: encode(EnrollmentTokenBody(tokenID: tokenID)), lifetime: token.expiresAt - now,
      audience: EnrollmentRouting.audience, after: current, issuedAt: now
    ).data
  }

  /// Signs an `enrollment-pending`, which asks the coordinator for the requests it holds.
  public func pendingRequest(current: VerifiedRoster) throws(EnrollmentAuthorityError) -> Data {
    try sign(
      .enrollmentPending, body: encode(EnrollmentPendingBody()), lifetime: EnrollmentRouting.pendingLifetime,
      audience: EnrollmentRouting.audience, after: current
    ).data
  }

  private static func fits(_ grant: EnrollmentGrant, _ roster: RosterDocument) -> Bool {
    let ids = Set(roster.identities.map(\.id))
    let roles = Set(roster.roles.map(\.name))
    let isNode = grant.kind == .node
    let caps = grant.capacityCaps
    return RosterIdentity.isValidID(grant.id) && [grant.owner, grant.deviceClass].allSatisfy(Token.isValid)
      && grant.labels.allSatisfy { Token.isValid($0) && !$0.contains("*") }
      && grant.supersedes.map { $0 != grant.id && ids.contains($0) } ?? true
      && grant.bindings.allSatisfy { roles.contains($0.role) }
      && (isNode ? caps?.memoryBytes != nil && caps?.cpuMillis != nil : caps == nil)
      && (isNode || !grant.vaultNode)
      && grant.relayMarksItCannotHold(carriedIn: roster).isEmpty
  }

  // MARK: Requests

  /// Checks a request against its token, under `chain`, every roster from the first. Any refusal after the request
  /// proved it holds the token spends the token, as does acceptance. Every refusal about the request is kept in the
  /// ledger (``hasRefused(_:)``) until the request's token expires, or for a token's lifetime when the ledger holds no
  /// token it names, so that the same envelope offered again is skipped rather than refused again. A refusal for the
  /// authority's own state (``refusesTheAuthority(_:missingPrekey:)``) is not kept.
  ///
  /// Check ``holds(_:)`` first: a router offers a request it holds until its response is stored, and a request held
  /// taken in again is refused `token_used`, since taking it in spent its token, and that refusal kept.
  public func receive(
    _ encoded: Data, chain: [VerifiedRoster]
  ) throws(EnrollmentAuthorityError) -> PendingApproval {
    var missingPrekey: UUID?
    do {
      return try check(encoded, chain: chain, missingPrekey: &missingPrekey)
    } catch {
      if !refusesTheAuthority(error, missingPrekey: missingPrekey) { keepRefusal(of: encoded) }
      throw error
    }
  }

  /// Whether `refusal` comes from the authority's own state, not the request: its chain is not whole; its signer
  /// cannot be sealed to, which only a session certificate could be, and the initializer refuses one; or it does not
  /// hold `missingPrekey`, the prekey the box names, because it holds no prekey at all, or because that one is a
  /// prekey it published which has not expired. Such a refusal says nothing about the request, and a later authority
  /// with that state restored opens it. While it holds a prekey, a box naming one it never published, or one past its
  /// expiry, is the request's: anyone can write any prekey id there. Holding none, it opens no request, so a box
  /// naming any id gains nothing by not being kept.
  private func refusesTheAuthority(_ refusal: EnrollmentAuthorityError, missingPrekey: UUID?) -> Bool {
    switch refusal {
    case .chainNotHeld, .signerNotAuthority:
      return true
    case .request(.box(.prekeyNotHeld)):
      guard let missingPrekey else { return false }
      let now = now
      return state.withLock { state in
        !state.prekeys.values.contains { now <= $0.expiresAt }
          || state.ledger.publishedPrekeys.contains { $0.id == missingPrekey && now <= $0.expiresAt }
      }
    default:
      return false
    }
  }

  /// - Parameter missingPrekey: set to the prekey id the box names when the authority holds no key for it.
  private func check(
    _ encoded: Data, chain: [VerifiedRoster], missingPrekey: inout UUID?
  ) throws(EnrollmentAuthorityError) -> PendingApproval {
    let current = try Self.head(of: chain)
    let envelope: EnrollmentEnvelope
    do {
      envelope = try EnrollmentEnvelope(parsing: encoded)
    } catch {
      throw .request(error)
    }
    guard
      let authority = AuthorityIdentity(
        fleetID: trust.fleetID, signer: signer.reference, identityKey: signer.identityKey.publicKey,
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite))
    else { throw .signerNotAuthority }
    let now = now
    let (received, grant) = try state.withLock {
      state throws(EnrollmentAuthorityError) -> (ReceivedEnrollment, EnrollmentGrant) in
      guard let index = state.ledger.tokens.firstIndex(where: { $0.id == envelope.tokenID }) else {
        throw .noOpenToken
      }
      let token = state.ledger.tokens[index]
      guard token.isOpen else { throw .tokenUsed }
      guard now <= token.expiresAt else { throw .tokenExpired }
      guard !state.ledger.requests.contains(where: { $0.id == envelope.requestID }) else {
        throw .duplicateRequest
      }
      let supersededKey = try Self.supersededKey(of: token.grant, in: current)
      let prekeys = state.prekeys.filter { now <= $0.value.expiresAt }
      let checked = Result { () throws(EnrollmentRequestRejection) in
        try ReceivedEnrollment.check(
          envelope, tokenHash: token.hash, grant: token.grant, authority: authority,
          supersededKey: supersededKey,
          privateKey: { id in
            guard let key = prekeys[id]?.key else {
              missingPrekey = id
              return nil
            }
            return key
          })
      }
      switch checked {
      case .success: state.ledger.tokens[index].isOpen = false
      case .failure(let error): if error.spendsToken { state.ledger.tokens[index].isOpen = false }
      }
      let received = try checked.mapError(EnrollmentAuthorityError.request).get()
      state.ledger.requests.append(
        EnrollmentLedger.Request(
          id: envelope.requestID, tokenID: token.id, claim: received.claim, replacement: received.replacement,
          state: .pending, wrongAttempts: 0))
      return (received, token.grant)
    }
    return PendingApproval(
      requestID: envelope.requestID, grant: grant, claim: received.claim,
      replacement: received.replacement, fingerprint: fingerprint(of: received.claim).shownByAuthority,
      ceilingApplies: EnrollmentCeiling.applies(to: received.claim))
  }
  private static func supersededKey(
    of grant: EnrollmentGrant, in current: VerifiedRoster
  ) throws(EnrollmentAuthorityError) -> CompositePublicKey? {
    try grant.supersedes.map { id throws(EnrollmentAuthorityError) in
      guard let identity = current.document.identities.first(where: { $0.id == id }),
        let key = try? CompositePublicKey(rawRepresentation: identity.identityKey.publicKey)
      else { throw .staleGrant }
      return key
    }
  }

  private func fingerprint(of claim: EnrollmentClaim) -> EnrollmentFingerprint {
    claim.fingerprint(
      authorityKey: signer.identityKey.publicKey, consolePresenceKey: signer.console?.presenceKey.publicKey)
  }

  /// The requests received and still pending, oldest first, each as ``receive(_:chain:)`` answered it: what an
  /// operator approves or denies, in a later run that restored the ledger. A request whose token was swept is gone.
  public var pendingApprovals: [PendingApproval] {
    state.withLock { state in
      state.ledger.requests.filter { $0.state == .pending }.compactMap { request in
        guard let token = state.ledger.tokens.first(where: { $0.id == request.tokenID }) else { return nil }
        return PendingApproval(
          requestID: request.id, grant: token.grant, claim: request.claim, replacement: request.replacement,
          fingerprint: fingerprint(of: request.claim).shownByAuthority,
          ceilingApplies: EnrollmentCeiling.applies(to: request.claim))
      }
    }
  }

  /// Whether the ledger holds request `requestID`, in any state. A router offers a request until its response is
  /// stored or its slot closes, so a later run sees it again; taking it in again would answer `token_used`.
  public func holds(_ requestID: UUID) -> Bool {
    state.withLock { state in state.ledger.requests.contains { $0.id == requestID } }
  }

  /// Whether the ledger keeps a refusal of `encoded`, by the SHA-256 of these exact bytes. A router offers a refused
  /// request until its slot closes, the same bytes each time, since the refusal is never answered, so a later run
  /// sees it again; checking it again would refuse it again.
  public func hasRefused(_ encoded: Data) -> Bool {
    let envelopeHash = Data(SHA256.hash(data: encoded))
    return state.withLock { state in state.ledger.refusals.contains { $0.envelopeHash == envelopeHash } }
  }

  /// Refusals dropped from the ledger at the maximum since this authority started.
  public var refusalsDropped: Int { state.withLock { $0.refusalsDropped } }

  /// Keeps a refusal of `encoded`, unless one is kept already, dropping the oldest kept past the maximum.
  private func keepRefusal(of encoded: Data) {
    let envelopeHash = Data(SHA256.hash(data: encoded))
    let tokenID = (try? EnrollmentEnvelope(parsing: encoded))?.tokenID
    let now = now
    state.withLock { state in
      guard !state.ledger.refusals.contains(where: { $0.envelopeHash == envelopeHash }) else { return }
      // A router holds a request only under a slot this authority opened, which closes by the token's expiry on the
      // router's clock, up to the clock tolerance behind this one: one naming no token the ledger holds is kept for as
      // long as any slot stays open.
      let tokenExpiry = state.ledger.tokens.first { $0.id == tokenID }?.expiresAt
      let expiresAt =
        tokenExpiry.map { $0 + SignedObjectVerifier.clockTolerance } ?? now + EnrollmentToken.lifetime
      let excess = state.ledger.refusals.count + 1 - maximumRefusals
      if excess > 0 {
        state.ledger.refusals.removeFirst(excess)
        state.refusalsDropped += excess
      }
      state.ledger.refusals.append(EnrollmentLedger.Refusal(envelopeHash: envelopeHash, expiresAt: expiresAt))
    }
  }

  /// Refuses a pending request. Nothing is sent: the device gives up when its token expires.
  public func deny(_ requestID: UUID) throws(EnrollmentAuthorityError) {
    try state.withLock { state throws(EnrollmentAuthorityError) in
      guard let index = state.ledger.requests.firstIndex(where: { $0.id == requestID }) else {
        throw .unknownRequest
      }
      guard state.ledger.requests[index].state == .pending else { throw .requestNotPending }
      state.ledger.requests[index].state = .denied
    }
  }

  // MARK: Approval

  /// Approves a pending request as `grant`, the token's or a narrowing of it, once the operator has typed the last
  /// two groups the device shows: writes the roster after `chain`'s head with the identity added (and a superseded one
  /// revoked, its relay marks passing to the new one), checks it as a node would, and signs a checkpoint and the
  /// response. `typedWords` is compared and never kept, logged or returned, nor is any refusal's reason built from it.
  public func approve(
    _ requestID: UUID, typedWords: String, grant: EnrollmentGrant, chain: [VerifiedRoster]
  ) throws(EnrollmentAuthorityError) -> EnrollmentApproval {
    let now = now
    return try state.withLock { state throws(EnrollmentAuthorityError) -> EnrollmentApproval in
      guard let index = state.ledger.requests.firstIndex(where: { $0.id == requestID }) else {
        throw .unknownRequest
      }
      let request = state.ledger.requests[index]
      guard let token = state.ledger.tokens.first(where: { $0.id == request.tokenID }) else {
        throw .unknownRequest
      }
      guard request.state == .pending else { throw .requestNotPending }
      guard now <= token.expiresAt else { throw .requestExpired }
      let claim = request.claim
      guard fingerprint(of: claim).matchesTypedWords(typedWords) else {
        state.ledger.requests[index].wrongAttempts += 1
        guard state.ledger.requests[index].wrongAttempts < Self.fingerprintAttempts else {
          state.ledger.requests[index].state = .refused
          throw .fingerprintAttemptsExhausted
        }
        throw .fingerprintMismatch
      }
      guard token.grant.admits(grant) else { throw .wideningRefused }
      let head = try Self.head(of: chain)
      guard chain.first(where: { $0.rosterVersion == token.rosterVersion })?.contentHash == token.rosterHash
      else {
        throw .chainNotHeld
      }
      guard !Self.anyRoster(of: chain, holds: grant.id) else { throw .idReused }
      guard
        !(EnrollmentCeiling.applies(to: claim) && EnrollmentCeiling.isExceeded(by: grant, in: head.document))
      else { throw .ceilingExceeded }

      let roster = try nextRoster(after: head, adding: grant, claim: claim)
      let checkpoint = try sign(
        .rosterCheckpoint, body: encode(CheckpointBody(rosterHash: roster.contentHash)),
        lifetime: Self.checkpointLifetime, audience: RosterVerifier.audience, after: roster)
      let response = try respond(to: claim, roster: roster, checkpoint: checkpoint.data)
      state.ledger.requests[index].state = .approved
      return EnrollmentApproval(roster: roster, checkpoint: checkpoint.data, response: response)
    }
  }

  /// The head of `chain` when the chain is whole: from the first roster, with no `previous_hash`, each roster's
  /// `previous_hash` the content hash of the one before. A node accepted each, so versions rise along it.
  private static func head(of chain: [VerifiedRoster]) throws(EnrollmentAuthorityError) -> VerifiedRoster {
    guard let head = chain.last, chain.first?.document.previousHash == nil,
      zip(chain, chain.dropFirst()).allSatisfy({ $1.document.previousHash == $0.contentHash })
    else { throw .chainNotHeld }
    return head
  }

  /// Whether an identity or the relay of some roster of `chain` had `id`. The relay's id is compared as bytes, as the
  /// roster verifier compares it.
  private static func anyRoster(of chain: [VerifiedRoster], holds id: String) -> Bool {
    chain.contains { roster in
      roster.document.relay.map { Array($0.id.utf8) == Array(id.utf8) } == true
        || roster.document.identities.contains { $0.id == id }
    }
  }

  private func nextRoster(
    after head: VerifiedRoster, adding grant: EnrollmentGrant, claim: EnrollmentClaim
  ) throws(EnrollmentAuthorityError) -> VerifiedRoster {
    var next = head.document
    let relay = grant.relayMarks(carriedIn: next)
    if let superseded = grant.supersedes {
      guard let index = next.identities.firstIndex(where: { $0.id == superseded }),
        grant.relayMarksItCannotHold(carriedIn: next).isEmpty
      else { throw .staleGrant }
      next.identities[index].status = .revoked
      // The marks pass to the new identity: the count of marked identities stays as it was.
      next.identities[index].relay = nil
    }
    next.identities.append(
      RosterIdentity(
        id: grant.id, kind: grant.kind, owner: grant.owner, identityKey: claim.identityKey,
        presenceKey: claim.presenceKey, deviceClass: grant.deviceClass, labels: grant.labels,
        bindings: grant.bindings, status: .active, expires: grant.expires, capacityCaps: grant.capacityCaps,
        relay: relay))
    if grant.vaultNode { next.vaultNodes.append(grant.id) }
    next.version += 1
    next.previousHash = head.contentHash
    let signed = try sign(
      .roster, body: encode(next), lifetime: Self.rosterLifetime, audience: RosterVerifier.audience,
      after: head, presence: true)
    do {
      return try trust.rosterVerifier(clock: clock, replayStore: InMemoryReplayStore()).verify(
        signed.data, current: head, highestEpochSeen: head.document.epoch)
    } catch {
      throw .roster(error)
    }
  }

  /// The response: the trust, the id, and the roster that adds the identity with its checkpoint, which the device
  /// catches up to. Its size does not grow with the fleet's history.
  private func respond(
    to claim: EnrollmentClaim, roster: VerifiedRoster, checkpoint: Data
  ) throws(EnrollmentAuthorityError) -> Data {
    guard let reply = claim.replyRecipient else { throw .sealingFailed }
    let uniqueID = SignedObjectHeader.newUniqueID()
    let sealed: Data
    do {
      sealed = try SealedBox.seal(
        encode(
          EnrollmentResponsePlaintext(
            trust: responseTrust, id: claim.id, roster: roster.encoded, checkpoint: checkpoint)),
        to: [reply],
        binding: EnrollmentResponse.binding(
          fleetID: trust.fleetID, signer: signer.reference, uniqueID: uniqueID))
    } catch {
      throw .sealingFailed
    }
    let body = EnrollmentResponseBody(requestID: claim.requestID, requestHash: claim.hash, sealed: sealed)
    let response = try sign(
      .enrollmentResponse, body: encode(body), lifetime: EnrollmentResponse.maximumLifetime,
      audience: EnrollmentResponse.audience, after: roster, uniqueID: uniqueID
    ).data
    guard response.count <= maximumResponseCount else { throw .responseTooLarge }
    return response
  }

  // MARK: Signing

  /// Signs as the authority, at `roster`'s epoch and version, issued at `issuedAt` or now; with the console's presence
  /// signature too when `presence` is set and the authority has a console.
  private func sign(
    _ type: ObjectType, body: Data, lifetime: Int64, audience: String, after roster: VerifiedRoster,
    presence: Bool = false, uniqueID: UUID = SignedObjectHeader.newUniqueID(), issuedAt: Int64? = nil
  ) throws(EnrollmentAuthorityError) -> (data: Data, uniqueID: UUID, expiresAt: Int64) {
    let issued = issuedAt ?? now
    let console = presence ? signer.console : nil
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: trust.fleetID,
      uniqueID: uniqueID, issuedAt: issued, expiresAt: issued + lifetime, epoch: roster.document.epoch,
      rosterVersion: roster.rosterVersion, signer: signer.reference,
      presenceSigner: console.map { .rosterKey($0.id) }, audience: audience)
    let signers =
      [ObjectSigner.identity(signer.reference, signer.identityKey)]
      + (console.map { [.presence(.rosterKey($0.id), $0.presenceKey)] } ?? [])
    do {
      return (
        try SignedObject.sign(header: header, body: body, signers: signers).encoded, uniqueID,
        header.expiresAt
      )
    } catch {
      throw .signingFailed
    }
  }

  private func encode(_ value: some Encodable) throws(EnrollmentAuthorityError) -> Data {
    do {
      return try JSONEncoder().encode(value)
    } catch {
      throw .signingFailed
    }
  }
}
