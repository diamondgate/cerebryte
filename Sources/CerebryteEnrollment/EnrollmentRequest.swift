import CerebryteProtocol
import Crypto
import Foundation

/// How the operator confirms the fingerprint on the device's side. A remote confirmation caps what approval may
/// grant (docs/spec/enrollment.md, "Ceiling").
public enum EnrollmentConfirmation: UInt8, Codable, Sendable, CaseIterable {
  /// At the device's own console.
  case localConsole = 1
  /// Over SSH, or with no console session.
  case remote = 2
}

/// A new key the device holds, and how each of its halves is held.
public struct EnrollmentKey: Sendable {
  public let signer: any CompositeSigningKey
  public let protection: KeyProtection

  public init(signer: any CompositeSigningKey, protection: KeyProtection) {
    self.signer = signer
    self.protection = protection
  }

  var rosterKey: RosterPublicKey {
    RosterPublicKey(publicKey: signer.publicKey.rawRepresentation, protection: protection)
  }
}

/// What the device asks for (docs/spec/enrollment.md, "Request"). The proofs of possession sign its ``hash``, so
/// they cover every field, the reply key included. The token is among the bytes hashed, but the claim keeps only the
/// hash, so neither side holds the token once the request is made or checked.
public struct EnrollmentClaim: Codable, Equatable, Sendable {
  public let fleetID: UUID
  /// The bundle's: SHA-256 of the authority's identity key.
  public let authorityKeyHash: Data
  public let requestID: UUID
  public let kind: IdentityKind
  public let id: String
  public let identityKey: RosterPublicKey
  public let presenceKey: RosterPublicKey?
  /// The X-Wing public key the response is sealed to.
  public let replyKey: Data
  public let confirmation: EnrollmentConfirmation
  /// The id this identity replaces, when the device still holds that identity's key.
  public let supersedes: String?
  /// SHA-256 of the claim's bytes, the token among them: what the proofs of possession sign and the response names.
  public let hash: Data

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case authorityKeyHash = "authority_key_hash"
    case requestID = "request_id"
    case kind, id
    case identityKey = "identity_key"
    case presenceKey = "presence_key"
    case replyKey = "reply_key"
    case confirmation, supersedes, hash
  }

  /// The reply key as the response is sealed to it: to the id asked for, named by the request id. Nil when no box
  /// can be sealed to it.
  var replyRecipient: SealRecipient? { SealRecipient(id: id, prekeyID: requestID, publicKey: replyKey) }
}

/// A claim with the bytes that carry it in a request, in the layout of docs/spec/enrollment.md, "Request", and the
/// token among them. It lives only while a request is made or opened.
struct EncodedClaim: Sendable {
  static let version: UInt16 = 1

  let claim: EnrollmentClaim
  let token: EnrollmentToken
  let encoded: Data

  init(
    fleetID: UUID, authorityKeyHash: Data, requestID: UUID, token: EnrollmentToken, kind: IdentityKind,
    id: String, identityKey: RosterPublicKey, presenceKey: RosterPublicKey?, replyKey: Data,
    confirmation: EnrollmentConfirmation, supersedes: String?
  ) {
    var writer = ByteWriter()
    writer.append(Self.version)
    writer.append(fleetID.enrollmentBytes)
    writer.append(authorityKeyHash)
    writer.append(requestID.enrollmentBytes)
    writer.append(token.bytes)
    writer.appendShort(Data(kind.rawValue.utf8))
    writer.appendShort(Data(id.utf8))
    Self.write(identityKey, to: &writer)
    writeOptional(presenceKey, to: &writer) { Self.write($0, to: &$1) }
    writer.appendLong(replyKey)
    writer.append(confirmation.rawValue)
    writeOptional(supersedes, to: &writer) { $1.appendShort(Data($0.utf8)) }
    encoded = writer.bytes
    self.token = token
    claim = EnrollmentClaim(
      fleetID: fleetID, authorityKeyHash: authorityKeyHash, requestID: requestID, kind: kind, id: id,
      identityKey: identityKey, presenceKey: presenceKey, replyKey: replyKey, confirmation: confirmation,
      supersedes: supersedes, hash: Data(SHA256.hash(data: encoded)))
  }

  /// Parses exactly; key bytes are judged later, by the authority's checks.
  init(parsing data: Data) throws(EnrollmentRequestRejection) {
    var reader = ByteReader(data)
    guard reader.read(UInt16.self) == Self.version, let fleet = reader.read(count: 16),
      let authorityKeyHash = reader.read(count: 32), let requestID = reader.read(count: 16),
      let token = reader.read(count: EnrollmentToken.byteCount).flatMap(EnrollmentToken.init(bytes:)),
      let kind = reader.readToken().flatMap(IdentityKind.init(rawValue:)), let id = reader.readToken(),
      let identityKey = Self.readKey(&reader), let presenceKey = readOptional(&reader, Self.readKey),
      let replyKey = reader.readLong(),
      let confirmation = reader.read(UInt8.self).flatMap(EnrollmentConfirmation.init(rawValue:)),
      let supersedes = readOptional(&reader, { $0.readToken() }), reader.isAtEnd
    else { throw .invalidRequest }
    self.init(
      fleetID: UUID(enrollmentBytes: fleet), authorityKeyHash: authorityKeyHash,
      requestID: UUID(enrollmentBytes: requestID),
      token: token, kind: kind, id: id, identityKey: identityKey, presenceKey: presenceKey,
      replyKey: replyKey,
      confirmation: confirmation, supersedes: supersedes)
  }

  private static func write(_ key: RosterPublicKey, to writer: inout ByteWriter) {
    writer.appendLong(key.publicKey)
    writer.append(storageByte(key.protection.mldsa))
    writer.append(storageByte(key.protection.ecdsa))
  }

  private static func readKey(_ reader: inout ByteReader) -> RosterPublicKey? {
    guard let raw = reader.readLong(), let mldsa = reader.read(UInt8.self).flatMap(storage),
      let ecdsa = reader.read(UInt8.self).flatMap(storage)
    else { return nil }
    return RosterPublicKey(publicKey: raw, protection: KeyProtection(mldsa: mldsa, ecdsa: ecdsa))
  }

  private static func storageByte(_ storage: KeyStorage) -> UInt8 {
    switch storage {
    case .hardware: 1
    case .software: 2
    }
  }

  private static func storage(_ byte: UInt8) -> KeyStorage? {
    switch byte {
    case 1: .hardware
    case 2: .software
    default: nil
    }
  }
}

/// `u8 0`, or `u8 1` and the value.
private func writeOptional<T>(
  _ value: T?, to writer: inout ByteWriter, _ write: (T, inout ByteWriter) -> Void
) {
  guard let value else {
    writer.append(UInt8(0))
    return
  }
  writer.append(UInt8(1))
  write(value, &writer)
}

/// What ``writeOptional(_:to:_:)`` writes: `.some(nil)` for an absent field, `.some(value)` for a present one, nil
/// when the bytes are wrong.
private func readOptional<T>(_ reader: inout ByteReader, _ read: (inout ByteReader) -> T?) -> T?? {
  switch reader.read(UInt8.self) {
  case 0: return .some(nil)
  case 1: return read(&reader).map { .some($0) }
  default: return nil
  }
}

/// A proof of possession (docs/spec/enrollment.md, "Proof of possession"): an RFC 10073 signature by a new key, or
/// by the key of the identity being replaced, over `u8 role || SHA-256(claim)` with the context
/// `cerebryte/v1/enrollment/proof`, outside the `object/` contexts of signed objects.
enum ProofOfPossession {
  static let context = Data("cerebryte/v1/enrollment/proof".utf8)

  enum Role: UInt8 {
    case identity = 1
    case presence = 2
    case superseded = 3
  }

  static func sign(
    _ role: Role, of claim: EnrollmentClaim, with key: any CompositeSigningKey
  ) throws(CompositeSignatureError) -> Data {
    try key.signature(for: message(role, claim), context: context)
  }

  static func verifies(_ proof: Data, _ role: Role, of claim: EnrollmentClaim, under key: CompositePublicKey)
    -> Bool
  {
    (try? key.verify(proof, for: message(role, claim), context: context)) != nil
  }

  private static func message(_ role: Role, _ claim: EnrollmentClaim) -> Data {
    Data([role.rawValue]) + claim.hash
  }
}

/// The sealed plaintext of a request: the claim and its proofs.
struct EnrollmentRequest: Sendable {
  let claim: EncodedClaim
  let identityProof: Data
  /// Present exactly when the claim has a presence key.
  let presenceProof: Data?
  /// Only when the claim names an identity it supersedes.
  let supersededProof: Data?

  init(claim: EncodedClaim, identityProof: Data, presenceProof: Data?, supersededProof: Data?) {
    self.claim = claim
    self.identityProof = identityProof
    self.presenceProof = presenceProof
    self.supersededProof = supersededProof
  }

  init(parsing data: Data) throws(EnrollmentRequestRejection) {
    var reader = ByteReader(data)
    guard let claimBytes = reader.readLong() else { throw .invalidRequest }
    let claim = try EncodedClaim(parsing: claimBytes)
    guard let identityProof = reader.readLong() else { throw .invalidRequest }
    var presenceProof: Data?
    if claim.claim.presenceKey != nil {
      guard let proof = reader.readLong() else { throw .invalidRequest }
      presenceProof = proof
    }
    guard let supersededProof = readOptional(&reader, { $0.readLong() }), reader.isAtEnd,
      supersededProof == nil || claim.claim.supersedes != nil
    else { throw .invalidRequest }
    self.init(
      claim: claim, identityProof: identityProof, presenceProof: presenceProof,
      supersededProof: supersededProof)
  }

  var encoded: Data {
    var writer = ByteWriter()
    writer.appendLong(claim.encoded)
    writer.appendLong(identityProof)
    if let presenceProof { writer.appendLong(presenceProof) }
    writeOptional(supersededProof, to: &writer) { $1.appendLong($0) }
    return writer.bytes
  }
}

/// What the device sends, and the router reads: the token id, the request id it chose, and the request sealed to
/// the authority's prekey (docs/spec/enrollment.md, "Request").
public struct EnrollmentEnvelope: Sendable {
  static let version: UInt16 = 1
  /// The most a router stores for one request.
  public static let maximumCount = 65_536

  public let tokenID: UUID
  /// 128 random bits: the device fetches the response by it.
  public let requestID: UUID
  let box: Data

  init(tokenID: UUID, requestID: UUID, box: Data) {
    self.tokenID = tokenID
    self.requestID = requestID
    self.box = box
  }

  public init(parsing data: Data) throws(EnrollmentRequestRejection) {
    var reader = ByteReader(data)
    guard data.count <= Self.maximumCount, reader.read(UInt16.self) == Self.version,
      let tokenID = reader.read(count: 16), let requestID = reader.read(count: 16),
      let box = reader.readLong(),
      reader.isAtEnd
    else { throw .invalidRequest }
    self.init(tokenID: UUID(enrollmentBytes: tokenID), requestID: UUID(enrollmentBytes: requestID), box: box)
  }

  public var encoded: Data {
    var writer = ByteWriter()
    writer.append(Self.version)
    writer.append(tokenID.enrollmentBytes)
    writer.append(requestID.enrollmentBytes)
    writer.appendLong(box)
    return writer.bytes
  }

  /// What the request box is bound to: there is no carrying signed object, so the identity the token binds stands
  /// as the signer and the request id as the unique id.
  static func binding(fleetID: UUID, id: String, requestID: UUID) -> SealBinding {
    SealBinding(purpose: .enrollmentRequest, fleetID: fleetID, signer: .rosterKey(id), uniqueID: requestID)
  }
}

/// Why the device could not prepare a request. Raw values are stable.
public enum EnrollmentPreparationError: String, Error, Equatable, Sendable, CaseIterable {
  /// The authority was checked against another bundle.
  case authorityMismatch = "authority_mismatch"
  /// The id or the superseded id is not a token, they are equal, or two new keys are the same.
  case invalidIdentity = "invalid_identity"
  case signingFailed = "signing_failed"
  case sealingFailed = "sealing_failed"
}

/// A request the device has prepared and sent, and what it needs to check the answer. The reply key's private half
/// stays with the caller.
public struct PendingEnrollment: Sendable {
  public let authority: VerifiedAuthority
  public let claim: EnrollmentClaim
  public let envelope: EnrollmentEnvelope

  public var requestID: UUID { claim.requestID }

  /// Prepares a request to `authority`, checked against `bundle`, for the identity `kind` and `id`: signs a proof by
  /// each new key, and by the old identity's key when `superseding` is given, then seals it to the authority.
  public init(
    bundle: EnrollmentBundle, authority: VerifiedAuthority, kind: IdentityKind, id: String,
    identityKey: EnrollmentKey, presenceKey: EnrollmentKey? = nil, replyKey: PrekeyPrivateKey,
    confirmation: EnrollmentConfirmation, superseding: (id: String, key: any CompositeSigningKey)? = nil
  ) throws(EnrollmentPreparationError) {
    guard authority.fleetID == bundle.fleetID,
      EnrollmentBundle.authorityKeyHash(of: authority.identityKey.rawRepresentation)
        == bundle.authorityKeyHash
    else { throw .authorityMismatch }
    let identity = identityKey.rosterKey
    let presence = presenceKey?.rosterKey
    guard Token.isValid(id), superseding.map({ Token.isValid($0.id) && $0.id != id }) ?? true,
      identity.publicKey != presence?.publicKey
    else { throw .invalidIdentity }
    let sent = EncodedClaim(
      fleetID: bundle.fleetID, authorityKeyHash: bundle.authorityKeyHash,
      requestID: SignedObjectHeader.newUniqueID(), token: bundle.token, kind: kind, id: id,
      identityKey: identity, presenceKey: presence, replyKey: replyKey.publicKeyRepresentation,
      confirmation: confirmation, supersedes: superseding?.id)
    let claim = sent.claim
    let request: EnrollmentRequest
    do {
      request = EnrollmentRequest(
        claim: sent,
        identityProof: try ProofOfPossession.sign(.identity, of: claim, with: identityKey.signer),
        presenceProof: try presenceKey.map { key throws(CompositeSignatureError) in
          try ProofOfPossession.sign(.presence, of: claim, with: key.signer)
        },
        supersededProof: try superseding.map { old throws(CompositeSignatureError) in
          try ProofOfPossession.sign(.superseded, of: claim, with: old.key)
        })
    } catch {
      throw .signingFailed
    }
    let box: Data
    do {
      box = try SealedBox.seal(
        request.encoded, to: [authority.recipient],
        binding: EnrollmentEnvelope.binding(fleetID: bundle.fleetID, id: id, requestID: claim.requestID))
    } catch {
      throw .sealingFailed
    }
    self.init(
      authority: authority, claim: claim,
      envelope: EnrollmentEnvelope(tokenID: bundle.token.id, requestID: claim.requestID, box: box))
  }

  init(authority: VerifiedAuthority, claim: EnrollmentClaim, envelope: EnrollmentEnvelope) {
    self.authority = authority
    self.claim = claim
    self.envelope = envelope
  }
}

/// Why the authority refused a request. ``reason`` is a stable string suitable as a metric label.
public enum EnrollmentRequestRejection: Error, Equatable, Sendable {
  /// The envelope or the request does not parse exactly.
  case invalidRequest
  /// The box did not open for the authority.
  case box(SealedBoxRejection)
  /// The request does not hold the token the envelope names.
  case tokenMismatch
  /// The claim names another fleet, authority key or request id than the authority and the envelope.
  case requestMismatch
  /// The claim's kind, id or superseded id is not the token's.
  case grantMismatch
  /// A new key does not parse, two are the same, or the reply key cannot be sealed to.
  case invalidKey
  /// A proof of possession is missing or does not verify.
  case invalidProof

  public var reason: String {
    switch self {
    case .invalidRequest: "invalid_request"
    case .box(let rejection): rejection.rawValue
    case .tokenMismatch: "token_mismatch"
    case .requestMismatch: "request_mismatch"
    case .grantMismatch: "grant_mismatch"
    case .invalidKey: "invalid_key"
    case .invalidProof: "invalid_proof"
    }
  }

  /// Whether the request proved it holds the token, so the token is spent. A router sees token ids, so nothing
  /// refused before the token is proven may spend one.
  public var spendsToken: Bool {
    switch self {
    case .invalidRequest, .box, .tokenMismatch: false
    case .requestMismatch, .grantMismatch, .invalidKey, .invalidProof: true
    }
  }
}

/// A request that opened and passed every check against its token: it waits for approval.
public struct ReceivedEnrollment: Sendable {
  /// How a replacement was shown, if the token supersedes an identity.
  public enum Replacement: String, Codable, Sendable {
    /// The superseded identity's key signed the request too.
    case provenByOldKey = "proven_by_old_key"
    case oldKeyUnavailable = "old_key_unavailable"
  }

  public let claim: EnrollmentClaim
  public let replacement: Replacement?

  /// The authority's checks of a request, in this order: the box opens under its binding, the request parses, it
  /// holds the token the envelope names, then (each spending the token) it names this fleet, authority and request, the token's
  /// identity, valid distinct keys, and proofs that verify.
  ///
  /// - Parameter supersededKey: the identity key of the identity the token supersedes, from the current roster.
  static func check(
    _ envelope: EnrollmentEnvelope, tokenHash: Data, grant: EnrollmentGrant, authority: AuthorityIdentity,
    supersededKey: CompositePublicKey?, privateKey: (UUID) -> PrekeyPrivateKey?
  ) throws(EnrollmentRequestRejection) -> ReceivedEnrollment {
    let request = try open(envelope, grant: grant, authority: authority, privateKey: privateKey)
    let token = request.claim.token
    let claim = request.claim.claim
    guard token.hash == tokenHash, envelope.tokenID == token.id else { throw .tokenMismatch }
    guard claim.fleetID == authority.fleetID, claim.authorityKeyHash == authority.keyHash,
      claim.requestID == envelope.requestID
    else { throw .requestMismatch }
    guard claim.kind == grant.kind, claim.id == grant.id,
      claim.supersedes == nil || claim.supersedes == grant.supersedes
    else { throw .grantMismatch }
    guard let identityKey = try? CompositePublicKey(rawRepresentation: claim.identityKey.publicKey),
      claim.presenceKey?.publicKey != claim.identityKey.publicKey,
      claim.replyRecipient != nil
    else { throw .invalidKey }
    var presenceKey: CompositePublicKey?
    if let raw = claim.presenceKey?.publicKey {
      guard let key = try? CompositePublicKey(rawRepresentation: raw) else { throw .invalidKey }
      presenceKey = key
    }
    guard ProofOfPossession.verifies(request.identityProof, .identity, of: claim, under: identityKey),
      presenceKey.map({ key in
        request.presenceProof.map { ProofOfPossession.verifies($0, .presence, of: claim, under: key) }
          ?? false
      }) ?? true
    else { throw .invalidProof }
    if let proof = request.supersededProof {
      guard let supersededKey, ProofOfPossession.verifies(proof, .superseded, of: claim, under: supersededKey)
      else { throw .invalidProof }
    }
    return ReceivedEnrollment(
      claim: claim,
      replacement: grant.supersedes.map { _ in
        request.supersededProof == nil ? .oldKeyUnavailable : .provenByOldKey
      })
  }

  private static func open(
    _ envelope: EnrollmentEnvelope, grant: EnrollmentGrant, authority: AuthorityIdentity,
    privateKey: (UUID) -> PrekeyPrivateKey?
  ) throws(EnrollmentRequestRejection) -> EnrollmentRequest {
    let plaintext: Data
    do {
      plaintext = try SealedBox.enrollmentBox(parsing: envelope.box).open(
        as: authority.recipientID,
        binding: EnrollmentEnvelope.binding(
          fleetID: authority.fleetID, id: grant.id, requestID: envelope.requestID),
        minimumSuite: authority.minimumSuite, privateKey: privateKey)
    } catch {
      throw .box(error)
    }
    return try EnrollmentRequest(parsing: plaintext)
  }
}

/// The authority as its own checks see it: its fleet, how it signs, its identity key and the suite floor of its
/// roster.
struct AuthorityIdentity: Sendable {
  let fleetID: UUID
  let signer: SignerReference
  let identityKey: CompositePublicKey
  let minimumSuite: SignatureSuite

  /// The name boxes sealed to the authority use for it.
  let recipientID: String

  /// Nil for a signer that cannot be an authority.
  init?(fleetID: UUID, signer: SignerReference, identityKey: CompositePublicKey, minimumSuite: SignatureSuite)
  {
    guard let recipientID = AuthorityPrekey.recipientID(of: signer) else { return nil }
    self.fleetID = fleetID
    self.signer = signer
    self.identityKey = identityKey
    self.minimumSuite = minimumSuite
    self.recipientID = recipientID
  }

  var keyHash: Data { EnrollmentBundle.authorityKeyHash(of: identityKey.rawRepresentation) }
}
