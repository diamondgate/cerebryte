import CerebryteProtocol
import Foundation

/// Why the authority refused an operation. ``reason`` is a stable string suitable as a metric label.
public enum EnrollmentAuthorityError: Error, Equatable, Sendable {
  /// The signer does not fit the fleet trust: the development key under development trust, or a vault node with a
  /// console under production trust with a genesis anchor.
  case signerNotAuthority
  /// The prekey's lifetime is not between one second and ``AuthorityPrekey/maximumLifetime``.
  case invalidLifetime
  /// The grant does not fit the current roster: an id in use or not a token, an unknown role or superseded identity,
  /// or caps or a vault role on the wrong kind.
  case invalidGrant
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
  /// The typed words are not the last group of the request's fingerprint.
  case fingerprintMismatch
  /// The approved grant is not the token's or a narrowing of it.
  case wideningRefused
  /// The request was confirmed remotely or holds a software key, and the grant goes above what that allows.
  case ceilingExceeded
  /// The roster changed since the token was issued: the id is now in use, or the superseded identity is gone.
  case staleGrant
  /// The chain does not run from version 1, one version at a time.
  case chainNotHeld
  /// The next roster failed the checks every node applies.
  case roster(RosterRejection)
  case signingFailed
  case sealingFailed

  public var reason: String {
    switch self {
    case .signerNotAuthority: "signer_not_authority"
    case .invalidLifetime: "invalid_lifetime"
    case .invalidGrant: "invalid_grant"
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
    case .wideningRefused: "widening_refused"
    case .ceilingExceeded: "ceiling_exceeded"
    case .staleGrant: "stale_grant"
    case .chainNotHeld: "chain_not_held"
    case .roster(let rejection): rejection.reason
    case .signingFailed: "signing_failed"
    case .sealingFailed: "sealing_failed"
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
/// asks for and how its keys are held, and the fingerprint to compare.
public struct PendingApproval: Sendable {
  public let requestID: UUID
  /// The token's grant: the most approval may give.
  public let grant: EnrollmentGrant
  public let claim: EnrollmentClaim
  public let replacement: ReceivedEnrollment.Replacement?
  public let fingerprint: EnrollmentFingerprint
  /// Whether the ceiling for a remote confirmation or a software key applies.
  public let ceilingApplies: Bool
}

/// An approved enrolment: the roster that adds the identity, a checkpoint of it, and the response for the device.
public struct EnrollmentApproval: Sendable {
  public let roster: VerifiedRoster
  public let checkpoint: Data
  /// A signed `enrollment-response`.
  public let response: Data
}

/// The authority's side of enrolment (docs/spec/enrollment.md): it issues tokens, receives requests, and approves
/// one into the next roster. It keeps only each token's hash. The ledger lives in memory; where it is stored is the
/// caller's.
public struct EnrollmentAuthority: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  static let rosterLifetime: Int64 = 3600
  static let checkpointLifetime: Int64 = 300

  private struct TokenRecord: Sendable {
    let hash: Data
    let grant: EnrollmentGrant
    let expiresAt: Int64
    var isOpen = true
  }

  private enum RequestState: Sendable { case pending, approved, denied }

  private struct RequestRecord: Sendable {
    let tokenID: UUID
    let received: ReceivedEnrollment
    var state = RequestState.pending
  }

  private let trust: FleetTrust
  private let responseTrust: ResponseTrust
  private let signer: EnrollmentSigner
  private let clock: any WallClock
  private var prekeys: [UUID: PrekeyPrivateKey] = [:]
  private var tokens: [UUID: TokenRecord] = [:]
  private var requests: [UUID: RequestRecord] = [:]

  public init(trust: FleetTrust, signer: EnrollmentSigner, clock: any WallClock)
    throws(EnrollmentAuthorityError)
  {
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
  }

  public var description: String { "EnrollmentAuthority(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }

  private var now: Int64 { wholeSeconds(clock.now()) }

  // MARK: Prekey

  /// Signs an `enrollment-prekey` for `key` and keeps the key to open requests sealed to it.
  public mutating func publishPrekey(
    _ key: PrekeyPrivateKey, lifetime: Int64 = AuthorityPrekey.maximumLifetime, current: VerifiedRoster
  ) throws(EnrollmentAuthorityError) -> Data {
    guard (1...AuthorityPrekey.maximumLifetime).contains(lifetime) else { throw .invalidLifetime }
    let body = EnrollmentPrekeyBody(
      publicKey: key.publicKeyRepresentation, console: signer.console?.id,
      consolePresenceKey: signer.console?.presenceKey.publicKey.rawRepresentation)
    let encoded = try sign(
      .enrollmentPrekey, body: encode(body), lifetime: lifetime, audience: AuthorityPrekey.audience,
      after: current)
    prekeys[encoded.uniqueID] = key
    return encoded.data
  }

  // MARK: Tokens

  /// Issues a token for `grant` and returns its bundle. The grant must fit `current`.
  public mutating func issue(
    _ grant: EnrollmentGrant, addressHint: String, current: VerifiedRoster
  ) throws(EnrollmentAuthorityError) -> EnrollmentBundle {
    guard Self.fits(grant, current.document) else { throw .invalidGrant }
    let token = EnrollmentToken()
    let bundle: EnrollmentBundle
    do {
      bundle = try EnrollmentBundle(
        fleetID: trust.fleetID, authorityKey: signer.identityKey.publicKey, token: token,
        addressHint: addressHint)
    } catch {
      throw .bundle(error)
    }
    tokens[token.id] = TokenRecord(
      hash: token.hash, grant: grant, expiresAt: now + EnrollmentToken.lifetime)
    return bundle
  }

  private static func fits(_ grant: EnrollmentGrant, _ roster: RosterDocument) -> Bool {
    let ids = Set(roster.identities.map(\.id))
    let roles = Set(roster.roles.map(\.name))
    let isNode = grant.kind == .node
    let caps = grant.capacityCaps
    return [grant.id, grant.owner, grant.deviceClass].allSatisfy(Token.isValid)
      && grant.labels.allSatisfy { Token.isValid($0) && !$0.contains("*") }
      && !ids.contains(grant.id)
      && grant.supersedes.map { $0 != grant.id && ids.contains($0) } ?? true
      && grant.bindings.allSatisfy { roles.contains($0.role) }
      && (isNode ? caps?.memoryBytes != nil && caps?.cpuMillis != nil : caps == nil)
      && (isNode || !grant.vaultNode)
  }

  // MARK: Requests

  /// Checks a request against its token. Any refusal after the request proved it holds the token spends the token,
  /// as does acceptance.
  public mutating func receive(
    _ encoded: Data, current: VerifiedRoster
  ) throws(EnrollmentAuthorityError) -> PendingApproval {
    let envelope: EnrollmentEnvelope
    do {
      envelope = try EnrollmentEnvelope(parsing: encoded)
    } catch {
      throw .request(error)
    }
    guard let token = tokens[envelope.tokenID] else { throw .noOpenToken }
    guard token.isOpen else { throw .tokenUsed }
    guard now <= token.expiresAt else { throw .tokenExpired }
    guard requests[envelope.requestID] == nil else { throw .duplicateRequest }
    let supersededKey = try token.grant.supersedes.map { id throws(EnrollmentAuthorityError) in
      guard let identity = current.document.identities.first(where: { $0.id == id }),
        let key = try? CompositePublicKey(rawRepresentation: identity.identityKey.publicKey)
      else { throw .staleGrant }
      return key
    }
    guard
      let authority = AuthorityIdentity(
        fleetID: trust.fleetID, signer: signer.reference, identityKey: signer.identityKey.publicKey,
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite))
    else { throw .signerNotAuthority }
    let prekeys = prekeys
    let received: ReceivedEnrollment
    do {
      received = try ReceivedEnrollment.check(
        envelope, tokenHash: token.hash, grant: token.grant, authority: authority,
        supersededKey: supersededKey,
        privateKey: { prekeys[$0] })
    } catch {
      if error.spendsToken { tokens[envelope.tokenID]?.isOpen = false }
      throw .request(error)
    }
    tokens[envelope.tokenID]?.isOpen = false
    requests[envelope.requestID] = RequestRecord(tokenID: envelope.tokenID, received: received)
    return PendingApproval(
      requestID: envelope.requestID, grant: token.grant, claim: received.claim,
      replacement: received.replacement, fingerprint: fingerprint(of: received.claim),
      ceilingApplies: EnrollmentCeiling.applies(to: received.claim))
  }

  private func fingerprint(of claim: EnrollmentClaim) -> EnrollmentFingerprint {
    claim.fingerprint(
      authorityKey: signer.identityKey.publicKey, consolePresenceKey: signer.console?.presenceKey.publicKey)
  }

  /// Refuses a pending request. Nothing is sent: the device gives up when its token expires.
  public mutating func deny(_ requestID: UUID) throws(EnrollmentAuthorityError) {
    guard let record = requests[requestID] else { throw .unknownRequest }
    guard record.state == .pending else { throw .requestNotPending }
    requests[requestID]?.state = .denied
  }

  // MARK: Approval

  /// Approves a pending request as `grant`, the token's or a narrowing of it, once the operator has typed the last
  /// group the device shows: writes the roster after `chain`'s head with the identity added (and a superseded one
  /// revoked), checks it as a node would, and signs a checkpoint and the response.
  public mutating func approve(
    _ requestID: UUID, typedLastGroup: String, grant: EnrollmentGrant, chain: [VerifiedRoster]
  ) throws(EnrollmentAuthorityError) -> EnrollmentApproval {
    guard let record = requests[requestID], let token = tokens[record.tokenID] else { throw .unknownRequest }
    guard record.state == .pending else { throw .requestNotPending }
    guard now <= token.expiresAt else { throw .requestExpired }
    let claim = record.received.claim
    guard fingerprint(of: claim).matchesLastGroup(typedLastGroup) else { throw .fingerprintMismatch }
    guard token.grant.admits(grant) else { throw .wideningRefused }
    guard let head = chain.last,
      chain.enumerated().allSatisfy({ $0.element.rosterVersion == UInt64($0.offset) + 1 })
    else { throw .chainNotHeld }
    guard
      !(EnrollmentCeiling.applies(to: claim) && EnrollmentCeiling.isExceeded(by: grant, in: head.document))
    else { throw .ceilingExceeded }

    let roster = try nextRoster(after: head, adding: grant, claim: claim)
    let checkpoint = try sign(
      .rosterCheckpoint, body: encode(CheckpointBody(rosterHash: roster.contentHash)),
      lifetime: Self.checkpointLifetime, audience: RosterVerifier.audience, after: roster)
    let response = try respond(
      to: record.received, id: grant.id, chain: chain.map(\.encoded) + [roster.encoded], after: roster)
    requests[requestID]?.state = .approved
    return EnrollmentApproval(roster: roster, checkpoint: checkpoint.data, response: response)
  }

  private func nextRoster(
    after head: VerifiedRoster, adding grant: EnrollmentGrant, claim: EnrollmentClaim
  ) throws(EnrollmentAuthorityError) -> VerifiedRoster {
    var next = head.document
    guard !next.identities.contains(where: { $0.id == grant.id }) else { throw .staleGrant }
    if let superseded = grant.supersedes {
      guard let index = next.identities.firstIndex(where: { $0.id == superseded }) else { throw .staleGrant }
      next.identities[index].status = .revoked
    }
    next.identities.append(
      RosterIdentity(
        id: grant.id, kind: grant.kind, owner: grant.owner, identityKey: claim.identityKey,
        presenceKey: claim.presenceKey, deviceClass: grant.deviceClass, labels: grant.labels,
        bindings: grant.bindings, status: .active, expires: grant.expires, capacityCaps: grant.capacityCaps))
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

  private func respond(
    to received: ReceivedEnrollment, id: String, chain: [Data], after roster: VerifiedRoster
  ) throws(EnrollmentAuthorityError) -> Data {
    let uniqueID = SignedObjectHeader.newUniqueID()
    let sealed: Data
    do {
      sealed = try SealedBox.seal(
        encode(EnrollmentResponsePlaintext(trust: responseTrust, id: id, rosters: chain)),
        to: [received.reply],
        binding: EnrollmentResponse.binding(
          fleetID: trust.fleetID, signer: signer.reference, uniqueID: uniqueID))
    } catch {
      throw .sealingFailed
    }
    let body = EnrollmentResponseBody(
      requestID: received.claim.requestID, requestHash: received.claim.hash, sealed: sealed)
    return try sign(
      .enrollmentResponse, body: encode(body), lifetime: EnrollmentResponse.maximumLifetime,
      audience: EnrollmentResponse.audience, after: roster, uniqueID: uniqueID
    ).data
  }

  // MARK: Signing

  /// Signs as the authority, at `roster`'s epoch and version; with the console's presence signature too when
  /// `presence` is set and the authority has a console.
  private func sign(
    _ type: ObjectType, body: Data, lifetime: Int64, audience: String, after roster: VerifiedRoster,
    presence: Bool = false, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws(EnrollmentAuthorityError) -> (data: Data, uniqueID: UUID) {
    let issued = now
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
      return (try SignedObject.sign(header: header, body: body, signers: signers).encoded, uniqueID)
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
