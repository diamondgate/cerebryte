import Crypto
import Foundation

/// Identifies the cryptographic suite of a signed object. Carried in the protected header, never negotiated;
/// the floor comes from the roster.
public struct SignatureSuite: RawRepresentable, Hashable, Comparable, Sendable {
  public let rawValue: UInt16

  public init(rawValue: UInt16) { self.rawValue = rawValue }

  /// Suite 1: RFC 10073 MLDSA65-ECDSA-P256-SHA512 composite signatures (``CompositePublicKey``), and sealed
  /// boxes with HPKE, the X-Wing KEM, HKDF-SHA256 and AES-256-GCM (``SealedBox``).
  public static let compositeMLDSA65ECDSAP256 = SignatureSuite(rawValue: 1)

  /// Suites this build can verify.
  static let supported: Set<SignatureSuite> = [.compositeMLDSA65ECDSAP256]

  public static func < (lhs: SignatureSuite, rhs: SignatureSuite) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The kind of a signed object. It selects the signature context, so a signature over one type never verifies
/// as another.
public struct ObjectType: Hashable, Sendable {
  public let name: String

  /// The context is "cerebryte/v<major>/object/<name>" and RFC 10073 caps it at 255 bytes; for major version 1
  /// the name may be up to 235 bytes.
  public init(_ name: String) throws(SignedObjectRejection) {
    guard Token.isValid(Data(name.utf8)),
      Self.context(name: name, major: ProtocolVersion.current.major).count <= 255
    else { throw .malformed }
    self.name = name
  }

  private init(unchecked name: String) { self.name = name }

  public static let roster = ObjectType(unchecked: "roster")
  /// The vault's statement that a roster is current (docs/spec/roster.md, "Checkpoints").
  public static let rosterCheckpoint = ObjectType(unchecked: "roster-checkpoint")
  /// The enrollment authority's public key for enrollment requests (docs/spec/enrollment.md). Never a `prekey`, so
  /// nothing seals a job to it.
  public static let enrollmentPrekey = ObjectType(unchecked: "enrollment-prekey")
  /// The authority's answer to an approved enrollment request (docs/spec/enrollment.md).
  public static let enrollmentResponse = ObjectType(unchecked: "enrollment-response")
  /// The authority's announcement of a token's id, which opens one request slot at the coordinator
  /// (docs/spec/enrollment.md, "Routing").
  public static let enrollmentToken = ObjectType(unchecked: "enrollment-token")
  /// The authority's request for the enrollment requests the coordinator holds (docs/spec/enrollment.md, "Routing").
  public static let enrollmentPending = ObjectType(unchecked: "enrollment-pending")
  /// A job and its scheduling header (docs/spec/job-spec.md).
  public static let jobSpec = ObjectType(unchecked: "job-spec")
  public static let jobCancel = ObjectType(unchecked: "job-cancel")
  public static let jobClaim = ObjectType(unchecked: "job-claim")
  public static let attemptStart = ObjectType(unchecked: "attempt-start")
  public static let heartbeat = ObjectType(unchecked: "heartbeat")
  public static let attemptResult = ObjectType(unchecked: "attempt-result")
  /// A worker's metrics, its totals since it started (docs/spec/metrics.md, "Worker reports").
  public static let nodeMetrics = ObjectType(unchecked: "node-metrics")
  /// The queue's tuning within the roster's bounds (docs/spec/job-spec.md).
  public static let schedulingTuning = ObjectType(unchecked: "scheduling-tuning")
  /// A node's public key for sealed boxes (docs/spec/sealed-box.md, "Prekeys").
  public static let prekey = ObjectType(unchecked: "prekey")
  /// Asks the coordinator for the rosters and the nodes' prekeys a submitter seals with
  /// (docs/spec/job-queue.md, "The directory").
  public static let directoryRequest = ObjectType(unchecked: "directory-request")
  /// The three messages of the handshake that opens an encrypted session (docs/spec/session.md, "Handshake").
  public static let sessionHello = ObjectType(unchecked: "session-hello")
  public static let sessionAccept = ObjectType(unchecked: "session-accept")
  public static let sessionFinish = ObjectType(unchecked: "session-finish")
  /// The authority's replacement of a node's clock mark that a clock running ahead left in the future
  /// (docs/spec/time.md, "Reset").
  public static let clockReset = ObjectType(unchecked: "clock-reset")
  /// The vault's list of the identities the fleet's relay admits (docs/spec/relay.md, "Admission").
  public static let relayAdmission = ObjectType(unchecked: "relay-admission")
  /// A model gateway's first message on the link it dials to the coordinator (docs/spec/link.md, "The sign-in").
  public static let gatewaySignIn = ObjectType(unchecked: "gateway-sign-in")
  /// A device's request to a model gateway, sent with the provider request it is bound to (docs/spec/gateway.md).
  public static let modelRequest = ObjectType(unchecked: "model-request")

  /// Composite signature context for this type under a protocol major version (docs/spec/signed-object.md).
  /// The `object/` namespace leaves room for other kinds of signature later.
  func signatureContext(major: Int) -> Data { Self.context(name: name, major: major) }

  private static func context(name: String, major: Int) -> Data {
    Data("cerebryte/v\(major)/object/\(name)".utf8)
  }
}

/// Who made a signature.
public enum SignerReference: Hashable, Sendable {
  /// A roster identity, by its `id`; the signature role picks its identity or presence key.
  case rosterKey(String)
  /// SHA-256 of a session certificate. Reserved for supervised agent sessions; verifiers refuse it until
  /// session certificates exist.
  case sessionCertificate(Data)
  /// The development signing key. Only a verifier explicitly in development mode resolves it.
  case developmentKey
}

/// Which of a signer's keys produced a signature.
public enum SignatureRole: UInt8, Hashable, Sendable {
  /// The identity key. Every object carries exactly one, first, by the header's signer.
  case identity = 1
  /// The presence key (Touch ID), for the `device` condition and the console's roster approval.
  case presence = 2
}

/// A signature slot's signer and role, as the protected header lists it.
public struct SignatureLabel: Hashable, Sendable {
  public let signer: SignerReference
  public let role: SignatureRole

  public init(signer: SignerReference, role: SignatureRole) {
    self.signer = signer
    self.role = role
  }
}

/// The protected header: every field is covered by every signature.
public struct SignedObjectHeader: Hashable, Sendable {
  public var protocolVersion: ProtocolVersion
  public var suite: SignatureSuite
  public var objectType: ObjectType
  public var fleetID: UUID
  /// 128 random bits. With the signer it identifies the object; signature bytes never do.
  public var uniqueID: UUID
  /// Unix seconds.
  public var issuedAt: Int64
  /// Unix seconds; must be later than `issuedAt`.
  public var expiresAt: Int64
  public var epoch: UInt64
  /// The roster version the signer's authority comes from. For a roster object, the version it replaces.
  public var rosterVersion: UInt64
  /// Makes the first signature, with its identity key.
  public var signer: SignerReference
  /// Makes the second signature, if any, with its presence key.
  public var presenceSigner: SignerReference?
  public var audience: String

  public init(
    protocolVersion: ProtocolVersion, suite: SignatureSuite, objectType: ObjectType, fleetID: UUID,
    uniqueID: UUID, issuedAt: Int64, expiresAt: Int64, epoch: UInt64, rosterVersion: UInt64,
    signer: SignerReference, presenceSigner: SignerReference? = nil, audience: String
  ) {
    self.protocolVersion = protocolVersion
    self.suite = suite
    self.objectType = objectType
    self.fleetID = fleetID
    self.uniqueID = uniqueID
    self.issuedAt = issuedAt
    self.expiresAt = expiresAt
    self.epoch = epoch
    self.rosterVersion = rosterVersion
    self.signer = signer
    self.presenceSigner = presenceSigner
    self.audience = audience
  }

  /// The signature slots, in order, that the object must carry: no more, no fewer.
  public var signatureLabels: [SignatureLabel] {
    [SignatureLabel(signer: signer, role: .identity)]
      + (presenceSigner.map { [SignatureLabel(signer: $0, role: .presence)] } ?? [])
  }

  /// 128 bits from the system's cryptographically secure generator (all bits random, not an RFC 9562 UUID).
  public static func newUniqueID() -> UUID { UUID(bytes: randomBytes(count: 16)) }
}

/// One signature: who, with which key, and the RFC 10073 composite signature bytes.
public struct SignatureSlot: Hashable, Sendable {
  public let signer: SignerReference
  public let role: SignatureRole
  public let signature: Data

  public init(signer: SignerReference, role: SignatureRole, signature: Data) {
    self.signer = signer
    self.role = role
    self.signature = signature
  }

  var label: SignatureLabel { SignatureLabel(signer: signer, role: role) }
}

/// A key that signs an object in a given slot.
public struct ObjectSigner: Sendable {
  public let reference: SignerReference
  public let role: SignatureRole
  public let key: any CompositeSigningKey

  public static func identity(_ reference: SignerReference, _ key: any CompositeSigningKey) -> ObjectSigner {
    ObjectSigner(reference: reference, role: .identity, key: key)
  }

  public static func presence(_ reference: SignerReference, _ key: any CompositeSigningKey) -> ObjectSigner {
    ObjectSigner(reference: reference, role: .presence, key: key)
  }
}

/// Why an object could not be signed. Nothing is emitted on failure.
public enum SignedObjectEncodingError: Error, Equatable, Sendable {
  /// A header field is out of range or not a valid token, or expiry is not after issued-at.
  case invalidHeader
  /// The signers are not exactly the header's signature labels, in order.
  case invalidSigners
  case signing(CompositeSignatureError)
}

/// A signed object in the COSE-shaped framing of docs/spec/signed-object.md: protected header, body digest,
/// body section (salt and body) and signatures.
///
/// Parsing checks structure only, including that the signature slots are exactly those the protected header
/// lists. Use ``SignedObjectVerifier`` before trusting anything in it.
public struct SignedObject: Sendable {
  static let saltCount = 32
  static let digestCount = 32
  static let maximumSignatureCount = 2

  public let header: SignedObjectHeader
  /// The protected header exactly as encoded; signatures cover these bytes.
  public let encodedHeader: Data
  /// SHA-256(salt || body).
  public let bodyDigest: Data
  public let salt: Data
  /// The exact body bytes (JSON). Verifiers parse these and never re-encode them.
  public let body: Data
  public let signatures: [SignatureSlot]

  /// The bytes each signature covers: protected header, then body digest.
  var signatureInput: Data { encodedHeader + bodyDigest }

  /// Whether the body section hashes to the signed digest.
  var bodyMatchesDigest: Bool { Data(SHA256.hash(data: salt + body)) == bodyDigest }

  /// SHA-256 of the signed content (protected header and body digest), never of signature bytes. Use it to
  /// chain or address objects; a mirrored or recombined signature leaves it unchanged.
  public var contentHash: Data { Data(SHA256.hash(data: signatureInput)) }

  public var encoded: Data {
    var writer = ByteWriter()
    writer.appendLong(encodedHeader)
    writer.append(bodyDigest)
    writer.appendLong(salt + body)
    writer.append(UInt8(signatures.count))
    for slot in signatures {
      slot.label.encode(into: &writer)
      writer.appendLong(slot.signature)
    }
    return writer.bytes
  }

  /// Signs `body` under `header` with a fresh salt. `signers` must match the header's signature labels in
  /// order.
  public static func sign(
    header: SignedObjectHeader, body: Data, signers: [ObjectSigner]
  ) throws(SignedObjectEncodingError) -> SignedObject {
    guard let encodedHeader = header.encoded() else { throw .invalidHeader }
    guard signers.map({ SignatureLabel(signer: $0.reference, role: $0.role) }) == header.signatureLabels
    else {
      throw .invalidSigners
    }

    let salt = randomBytes(count: saltCount)
    let digest = Data(SHA256.hash(data: salt + body))
    let input = encodedHeader + digest
    let context = header.objectType.signatureContext(major: header.protocolVersion.major)
    var signatures: [SignatureSlot] = []
    for signer in signers {
      do throws(CompositeSignatureError) {
        let signature = try signer.key.signature(for: input, context: context)
        signatures.append(SignatureSlot(signer: signer.reference, role: signer.role, signature: signature))
      } catch {
        throw .signing(error)
      }
    }
    return SignedObject(
      header: header, encodedHeader: encodedHeader, bodyDigest: digest, salt: salt, body: body,
      signatures: signatures)
  }

  /// Parses strictly: exact lengths, no trailing bytes, known enumerations, a supported protocol version, and
  /// signature slots exactly as the protected header lists them.
  public init(parsing data: Data) throws(SignedObjectRejection) {
    var reader = ByteReader(data)
    guard let encodedHeader = reader.readLong(),
      let digest = reader.read(count: Self.digestCount),
      let section = reader.readLong(), section.count >= Self.saltCount,
      let count = reader.read(UInt8.self), (1...Self.maximumSignatureCount).contains(Int(count))
    else { throw .malformed }
    var signatures: [SignatureSlot] = []
    for _ in 0..<count {
      guard let label = SignatureLabel(reading: &reader), let signature = reader.readLong() else {
        throw .malformed
      }
      signatures.append(SignatureSlot(signer: label.signer, role: label.role, signature: signature))
    }
    guard reader.isAtEnd else { throw .malformed }

    let header = try SignedObjectHeader(parsing: encodedHeader)
    guard signatures.map(\.label) == header.signatureLabels else { throw .signerListMismatch }
    self.init(
      header: header, encodedHeader: encodedHeader, bodyDigest: digest,
      salt: Data(section.prefix(Self.saltCount)),
      body: Data(section.dropFirst(Self.saltCount)), signatures: signatures)
  }

  private init(
    header: SignedObjectHeader, encodedHeader: Data, bodyDigest: Data, salt: Data, body: Data,
    signatures: [SignatureSlot]
  ) {
    self.header = header
    self.encodedHeader = encodedHeader
    self.bodyDigest = bodyDigest
    self.salt = salt
    self.body = body
    self.signatures = signatures
  }
}

// MARK: - Header encoding

extension SignedObjectHeader {
  /// The protected header bytes, or nil if a field cannot be encoded.
  func encoded() -> Data? {
    guard let major = UInt16(exactly: protocolVersion.major),
      let minor = UInt16(exactly: protocolVersion.minor),
      Token.isValid(Data(audience.utf8)), signer.isEncodable, presenceSigner?.isEncodable ?? true,
      expiresAt > issuedAt
    else { return nil }
    var writer = ByteWriter()
    writer.append(major)
    writer.append(minor)
    writer.append(suite.rawValue)
    writer.appendShort(Data(objectType.name.utf8))
    writer.append(fleetID.bytes)
    writer.append(uniqueID.bytes)
    writer.append(issuedAt)
    writer.append(expiresAt)
    writer.append(epoch)
    writer.append(rosterVersion)
    writer.append(UInt8(signatureLabels.count))
    for label in signatureLabels { label.encode(into: &writer) }
    writer.appendShort(Data(audience.utf8))
    return writer.bytes
  }

  /// Checks the protocol version before anything else, since a different version may lay the rest out
  /// differently.
  init(parsing data: Data) throws(SignedObjectRejection) {
    var reader = ByteReader(data)
    guard let major = reader.read(UInt16.self), let minor = reader.read(UInt16.self) else { throw .malformed }
    let version = ProtocolVersion(major: Int(major), minor: Int(minor))
    guard version >= ProtocolVersion.oldestAccepted else { throw .protocolVersionBelowFloor }
    guard version <= ProtocolVersion.current else { throw .unsupportedProtocolVersion }
    guard let suite = reader.read(UInt16.self),
      let typeName = reader.readToken(), let objectType = try? ObjectType(typeName),
      let fleet = reader.read(count: 16), let unique = reader.read(count: 16),
      let issuedAt = reader.read(UInt64.self).map(Int64.init(bitPattern:)),
      let expiresAt = reader.read(UInt64.self).map(Int64.init(bitPattern:)),
      let epoch = reader.read(UInt64.self), let rosterVersion = reader.read(UInt64.self),
      let labels = Self.readSignerList(&reader),
      let audience = reader.readToken(),
      expiresAt > issuedAt, reader.isAtEnd
    else { throw .malformed }
    self.init(
      protocolVersion: version, suite: SignatureSuite(rawValue: suite), objectType: objectType,
      fleetID: UUID(bytes: fleet), uniqueID: UUID(bytes: unique), issuedAt: issuedAt, expiresAt: expiresAt,
      epoch: epoch, rosterVersion: rosterVersion, signer: labels.signer,
      presenceSigner: labels.presenceSigner,
      audience: audience)
  }

  /// u8 count, then labels: exactly one identity label first and at most one presence label after it.
  private static func readSignerList(
    _ reader: inout ByteReader
  ) -> (signer: SignerReference, presenceSigner: SignerReference?)? {
    guard let count = reader.read(UInt8.self), (1...SignedObject.maximumSignatureCount).contains(Int(count))
    else { return nil }
    var labels: [SignatureLabel] = []
    for _ in 0..<count {
      guard let label = SignatureLabel(reading: &reader) else { return nil }
      labels.append(label)
    }
    guard labels[0].role == .identity, labels.dropFirst().allSatisfy({ $0.role == .presence }) else {
      return nil
    }
    return (labels[0].signer, labels.count == 2 ? labels[1].signer : nil)
  }
}

extension ProtocolVersion {
  /// Verifiers accept the current and the previous minor version (docs/protocol.md).
  static var oldestAccepted: ProtocolVersion {
    ProtocolVersion(major: current.major, minor: max(0, current.minor - 1))
  }
}

// MARK: - Signer reference encoding

extension SignatureLabel {
  /// SignerReference, then the role byte.
  func encode(into writer: inout ByteWriter) {
    signer.encode(into: &writer)
    writer.append(role.rawValue)
  }

  init?(reading reader: inout ByteReader) {
    guard let signer = SignerReference(reading: &reader),
      let role = reader.read(UInt8.self).flatMap(SignatureRole.init(rawValue:))
    else { return nil }
    self.init(signer: signer, role: role)
  }
}

extension SignerReference {
  private enum Kind: UInt8 {
    case rosterKey = 1
    case sessionCertificate = 2
    case developmentKey = 3
  }

  /// The wire encoding of the reference: a stable key for storage, such as a persistent replay store.
  public var wireEncoding: Data {
    var writer = ByteWriter()
    encode(into: &writer)
    return writer.bytes
  }

  var isEncodable: Bool {
    switch self {
    case .rosterKey(let id): Token.isValid(Data(id.utf8))
    case .sessionCertificate(let hash): hash.count == 32
    case .developmentKey: true
    }
  }

  func encode(into writer: inout ByteWriter) {
    switch self {
    case .rosterKey(let id):
      writer.append(Kind.rosterKey.rawValue)
      writer.appendShort(Data(id.utf8))
    case .sessionCertificate(let hash):
      writer.append(Kind.sessionCertificate.rawValue)
      writer.append(hash)
    case .developmentKey:
      writer.append(Kind.developmentKey.rawValue)
    }
  }

  init?(reading reader: inout ByteReader) {
    switch reader.read(UInt8.self).flatMap(Kind.init(rawValue:)) {
    case .rosterKey:
      guard let id = reader.readToken() else { return nil }
      self = .rosterKey(id)
    case .sessionCertificate:
      guard let hash = reader.read(count: 32) else { return nil }
      self = .sessionCertificate(hash)
    case .developmentKey:
      self = .developmentKey
    case nil:
      return nil
    }
  }
}

// MARK: - Small encodings

/// Names on the wire and in the roster: 1–255 bytes of printable ASCII without spaces, so no two
/// differently-encoded strings look alike. Checked on raw bytes, before any string decoding, which could
/// otherwise drop a byte-order mark.
public enum Token {
  /// Bytes of a token at most, as its `short` length allows.
  static let maximumCount = 255

  static func isValid(_ bytes: Data) -> Bool {
    (1...maximumCount).contains(bytes.count) && bytes.allSatisfy { (0x21...0x7E).contains($0) }
  }

  public static func isValid(_ value: String) -> Bool { isValid(Data(value.utf8)) }
}

extension ByteReader {
  /// A `short` field holding a token; the bytes are checked before they become a string.
  package mutating func readToken() -> String? {
    guard let bytes = readShort(), Token.isValid(bytes) else { return nil }
    return String(decoding: bytes, as: UTF8.self)
  }
}

extension UUID {
  var bytes: Data { withUnsafeBytes(of: uuid) { Data($0) } }

  /// Callers pass exactly 16 bytes (a fixed-length read or ``randomBytes(count:)``).
  init(bytes: Data) {
    let b = [UInt8](bytes)
    self.init(
      uuid: (
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
      ))
  }
}

/// From the system's cryptographically secure generator (arc4random on Apple platforms, getrandom on Linux).
package func randomBytes(count: Int) -> Data {
  var generator = SystemRandomNumberGenerator()
  return Data((0..<count).map { _ in generator.next() })
}
