import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment

/// An enrollment authority over a test fleet: the vault node `vault-1` with the console `console-1` (production), or
/// the development key. Keys are the fleet's shared throwaway keys; the device's are shared per process too.
struct AuthorityFixture {
  static let deviceID = "mac-9"
  static let deviceKey = Result { try SoftwareCompositeSigningKey() }
  static let devicePresenceKey = Result { try SoftwareCompositeSigningKey() }
  static let otherKey = Result { try SoftwareCompositeSigningKey() }
  static let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
  static let software = KeyProtection(mldsa: .software, ecdsa: .software)

  let fleet: Fleet
  let prekey: PrekeyPrivateKey
  let token: EnrollmentToken
  /// The authority's `enrollment-prekey` for ``prekey``, made once so every request names the same prekey id.
  private(set) var prekeyEncoded = Data()
  private(set) var prekeyID = SignedObjectHeader.newUniqueID()

  init(trust: Fleet.Trust = .production, token: EnrollmentToken = EnrollmentToken()) throws {
    fleet = try Fleet(trust: trust)
    prekey = try PrekeyPrivateKey()
    self.token = token
    prekeyEncoded = try prekeyObject()
    prekeyID = try SignedObject(parsing: prekeyEncoded).header.uniqueID
  }

  var now: Int64 { fleet.clock.unixSeconds }
  var isDevelopment: Bool { fleet.trust == .development }
  var signer: SignerReference { isDevelopment ? .developmentKey : .rosterKey(Fleet.vault) }
  var key: SoftwareCompositeSigningKey { isDevelopment ? fleet.developmentKey : fleet.key(Fleet.vault) }

  var identity: AuthorityIdentity {
    get throws {
      guard
        let identity = AuthorityIdentity(
          fleetID: Fleet.fleetID, signer: signer, identityKey: key.publicKey,
          minimumSuite: .compositeMLDSA65ECDSAP256)
      else { throw FixtureError.noAuthority }
      return identity
    }
  }

  func bundle(token: EnrollmentToken? = nil, key: CompositePublicKey? = nil) throws -> EnrollmentBundle {
    try EnrollmentBundle(
      fleetID: Fleet.fleetID, authorityKey: key ?? self.key.publicKey, token: token ?? self.token,
      addressHint: "127.0.0.1:7600")
  }

  /// The authority's `enrollment-prekey`, each field overridable to build a bad one.
  func prekeyObject(
    signer: SignerReference? = nil, signingKey: SoftwareCompositeSigningKey? = nil, issuedAt: Int64? = nil,
    lifetime: Int64 = 86_400, audience: String = AuthorityPrekey.audience, fleetID: UUID = Fleet.fleetID,
    type: ObjectType = .enrollmentPrekey, body: Data? = nil, presence: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    let signer = signer ?? self.signer
    let issued = issuedAt ?? now
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime, epoch: 1,
      rosterVersion: 1, signer: signer, presenceSigner: presence.map { _ in signer }, audience: audience)
    let signers: [ObjectSigner] =
      [.identity(signer, signingKey ?? key)] + (presence.map { [.presence(signer, $0)] } ?? [])
    return try SignedObject.sign(header: header, body: body ?? defaultBody(), signers: signers).encoded
  }

  func defaultBody() throws -> Data {
    try JSONEncoder().encode(
      EnrollmentPrekeyBody(
        publicKey: prekey.publicKeyRepresentation, console: isDevelopment ? nil : Fleet.console,
        consolePresenceKey: isDevelopment ? nil : fleet.consolePresenceKey.publicKey.rawRepresentation))
  }

  func verifiedAuthority(bundle: EnrollmentBundle? = nil) throws -> VerifiedAuthority {
    try AuthorityPrekey.check(
      prekeyEncoded, authorityKey: key.publicKey.rawRepresentation, bundle: bundle ?? self.bundle(),
      clock: fleet.clock)
  }

  /// A second recipient for a box that must have one.
  static func strayRecipient() throws -> SealRecipient {
    try #require(
      SealRecipient(
        id: "stray-1", prekeyID: SignedObjectHeader.newUniqueID(),
        publicKey: PrekeyPrivateKey().publicKeyRepresentation))
  }

  /// What the token binds by default: a worker node.
  static func grant(id: String = deviceID, supersedes: String? = nil) -> EnrollmentGrant {
    EnrollmentGrant(
      kind: .node, id: id, owner: "operator", deviceClass: "mac", labels: ["apple-silicon", "macos"],
      bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)], capacityCaps: Fleet.defaultCaps,
      supersedes: supersedes)
  }

  /// A request from the device for `grant`'s identity, prepared as a device would.
  func pending(
    id: String = deviceID, kind: IdentityKind = .node, presence: Bool = false,
    confirmation: EnrollmentConfirmation = .localConsole, protection: KeyProtection = hardware,
    superseding: (id: String, key: any CompositeSigningKey)? = nil, bundle: EnrollmentBundle? = nil,
    replyKey: PrekeyPrivateKey? = nil
  ) throws -> PendingEnrollment {
    let bundle = try bundle ?? self.bundle()
    return try PendingEnrollment(
      bundle: bundle, authority: verifiedAuthority(bundle: bundle), kind: kind, id: id,
      identityKey: EnrollmentKey(signer: try Self.deviceKey.get(), protection: protection),
      presenceKey: presence
        ? EnrollmentKey(signer: try Self.devicePresenceKey.get(), protection: Self.hardware) : nil,
      replyKey: replyKey ?? PrekeyPrivateKey(), confirmation: confirmation, superseding: superseding)
  }

  /// The authority's check of `envelope` against this fixture's token and `grant`.
  func check(
    _ envelope: EnrollmentEnvelope, grant: EnrollmentGrant = grant(), supersededKey: CompositePublicKey? = nil
  ) throws -> ReceivedEnrollment {
    try ReceivedEnrollment.check(
      envelope, tokenHash: token.hash, grant: grant, authority: identity, supersededKey: supersededKey,
      privateKey: { [prekey, prekeyID] in $0 == prekeyID ? prekey : nil })
  }

  /// An envelope holding `request` sealed to the authority, and to `alsoTo` if given, bound as `id`'s request
  /// `requestID`: for requests a device would never prepare.
  func envelope(
    _ request: EnrollmentRequest, id: String = deviceID, requestID: UUID? = nil, tokenID: UUID? = nil,
    alsoTo stray: SealRecipient? = nil
  ) throws -> EnrollmentEnvelope {
    let requestID = requestID ?? request.claim.claim.requestID
    let box = try SealedBox.seal(
      request.encoded, to: [verifiedAuthority().recipient] + (stray.map { [$0] } ?? []),
      binding: EnrollmentEnvelope.binding(fleetID: Fleet.fleetID, id: id, requestID: requestID))
    return EnrollmentEnvelope(tokenID: tokenID ?? token.id, requestID: requestID, box: box)
  }

  /// A claim like a device's, with the bytes that carry it, each field overridable.
  func claim(
    fleetID: UUID = Fleet.fleetID, requestID: UUID = SignedObjectHeader.newUniqueID(),
    token: EnrollmentToken? = nil,
    kind: IdentityKind = .node, id: String = deviceID, identityKey: Data? = nil,
    presenceKey: RosterPublicKey? = nil,
    replyKey: Data? = nil, supersedes: String? = nil
  ) throws -> EncodedClaim {
    EncodedClaim(
      fleetID: fleetID, authorityKeyHash: try bundle().authorityKeyHash, requestID: requestID,
      token: token ?? self.token, kind: kind, id: id,
      identityKey: RosterPublicKey(
        publicKey: try identityKey ?? Self.deviceKey.get().publicKey.rawRepresentation,
        protection: Self.hardware),
      presenceKey: presenceKey, replyKey: try replyKey ?? PrekeyPrivateKey().publicKeyRepresentation,
      confirmation: .localConsole, supersedes: supersedes)
  }

  /// `claim` with an identity proof by `key` (the device's key by default).
  func request(
    _ claim: EncodedClaim, identityProof: Data? = nil, presenceProof: Data? = nil,
    supersededProof: Data? = nil
  ) throws -> EnrollmentRequest {
    EnrollmentRequest(
      claim: claim,
      identityProof: try identityProof
        ?? ProofOfPossession.sign(.identity, of: claim.claim, with: Self.deviceKey.get()),
      presenceProof: presenceProof, supersededProof: supersededProof)
  }
}

enum FixtureError: Error {
  case noAuthority
}
