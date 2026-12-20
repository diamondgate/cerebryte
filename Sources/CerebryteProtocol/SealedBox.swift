import Crypto
import Foundation

/// What a sealed box is for. It is part of the box's binding, so a box made for one purpose never opens as
/// another.
public enum SealPurpose: String, CaseIterable, Sendable {
  /// A job spec's payload, sealed by its submitter.
  case jobPayload = "job-payload"
  case enrollmentRequest = "enrollment-request"
  case enrollmentResponse = "enrollment-response"
}

/// What a box is bound to (docs/spec/sealed-box.md, "Binding"): its purpose, and the fleet, signer and unique id of
/// the signed object that carries it. A box copied into another object, fleet or purpose does not open.
public struct SealBinding: Hashable, Sendable {
  public var purpose: SealPurpose
  public var fleetID: UUID
  public var signer: SignerReference
  public var uniqueID: UUID

  public init(purpose: SealPurpose, fleetID: UUID, signer: SignerReference, uniqueID: UUID) {
    self.purpose = purpose
    self.fleetID = fleetID
    self.signer = signer
    self.uniqueID = uniqueID
  }

  /// `short("cerebryte/v1/seal/" || purpose) || fleet id || SignerReference || unique id`; nil when the signer
  /// cannot be encoded.
  var encoded: Data? {
    guard signer.isEncodable else { return nil }
    var writer = ByteWriter()
    writer.appendShort(Data("cerebryte/v1/seal/\(purpose.rawValue)".utf8))
    writer.append(fleetID.bytes)
    signer.encode(into: &writer)
    writer.append(uniqueID.bytes)
    return writer.bytes
  }

  /// HPKE `info` and associated data of one recipient's wrap of the content key.
  func wrapContext(_ binding: Data, recipient: String, prekeyID: UUID) -> Data {
    var writer = ByteWriter()
    writer.append(binding)
    writer.appendShort(Data(recipient.utf8))
    writer.append(prekeyID.bytes)
    return writer.bytes
  }

  /// Associated data of the content: binds it to the whole recipient list as received.
  func contentContext(_ binding: Data, header: Data) -> Data { binding + Data(SHA256.hash(data: header)) }
}

/// A key a box can be sealed to: the recipient's roster id, the id naming the key, and its X-Wing public key. Only a
/// checked key supplies one: a node's prekey, which a roster node signed, or in enrollment the authority's
/// `enrollment-prekey`, which the bundle pins, or a device's reply key, which its proofs cover.
public struct SealRecipient: Sendable {
  public let id: String
  public let prekeyID: UUID
  let publicKey: XWingMLKEM768X25519.PublicKey

  init(id: String, prekeyID: UUID, publicKey: XWingMLKEM768X25519.PublicKey) {
    self.id = id
    self.prekeyID = prekeyID
    self.publicKey = publicKey
  }
}

public enum PrekeyKeyError: Error, Equatable, Sendable {
  case keyGenerationFailed
  /// Not a 32-byte seed, or not an integrity-checked representation whose check holds.
  case malformed
}

/// The private half of a prekey: a software X-Wing key, since secure hardware holds no X25519 key.
public struct PrekeyPrivateKey: Sendable {
  static let seedCount = 32
  /// Bytes of an X-Wing public key.
  public static let publicKeyCount = 1216

  let xwing: XWingMLKEM768X25519.PrivateKey

  public init() throws(PrekeyKeyError) {
    do {
      xwing = try XWingMLKEM768X25519.PrivateKey.generate()
    } catch {
      throw .keyGenerationFailed
    }
  }

  /// From the 32-byte seed X-Wing keys are exchanged as (docs/protocol.md, "Suite"); never HPKE DeriveKeyPair.
  init(seed: Data) throws(PrekeyKeyError) {
    guard seed.count == Self.seedCount else { throw .malformed }
    do {
      xwing = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: seed, publicKey: nil)
    } catch {
      throw .malformed
    }
  }

  var seed: Data { xwing.seedRepresentation }

  /// The public key, as a prekey object's body carries it.
  public var publicKeyRepresentation: Data { xwing.publicKey.rawRepresentation }
}

/// Kept as the key's integrity-checked representation: the 32-byte seed, then the SHA3-256 of the public key, which
/// the library checks again on load, so a damaged file is refused rather than read as another key.
extension PrekeyPrivateKey: TaggedSecret {
  package static var representationCount: Int { 64 }

  package static func generate() throws -> PrekeyPrivateKey { try PrekeyPrivateKey() }

  package init(representation: Data) throws {
    guard representation.count == Self.representationCount else { throw PrekeyKeyError.malformed }
    do {
      xwing = try XWingMLKEM768X25519.PrivateKey(integrityCheckedRepresentation: representation)
    } catch {
      throw PrekeyKeyError.malformed
    }
  }

  package var representation: Data { xwing.integrityCheckedRepresentation }
}

// Keeps key material out of logs, string interpolation and dump().
extension PrekeyPrivateKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "PrekeyPrivateKey(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Why a box was not sealed. Raw values are stable.
public enum SealingError: String, Error, Equatable, Sendable, CaseIterable {
  case noRecipients = "no_recipients"
  /// More than ``SealedBox/maximumRecipients``.
  case tooManyRecipients = "too_many_recipients"
  /// Two prekeys of one node.
  case duplicateRecipient = "duplicate_recipient"
  case payloadTooLarge = "payload_too_large"
  /// The binding's signer cannot be encoded.
  case invalidBinding = "invalid_binding"
  case sealingFailed = "sealing_failed"
}

/// Why a box was not opened, in the order the checks run (docs/spec/sealed-box.md, "Opening"). Raw values are
/// stable and suitable as metric labels.
public enum SealedBoxRejection: String, Error, Equatable, Sendable, CaseIterable {
  /// The box does not parse exactly: version, counts, order, lengths, no trailing bytes.
  case invalidSealedPayload = "invalid_sealed_payload"
  case unknownSuite = "unknown_suite"
  case suiteBelowFloor = "suite_below_floor"
  /// The opener is not among the box's recipients.
  case notARecipient = "payload_not_for_this_node"
  /// The opener no longer holds the prekey the box names for it.
  case prekeyNotHeld = "prekey_not_held"
  /// A wrap or the content did not open under the binding: corruption, tampering or a box lifted from elsewhere.
  case unsealFailed = "payload_unseal_failed"
  /// The plaintext's length or padding is wrong: reported as a payload breaking its rules.
  case invalidPadding = "invalid_payload"
}

/// A payload encrypted once and its key wrapped for each recipient with HPKE (RFC 9180) and the X-Wing KEM, in the
/// layout of docs/spec/sealed-box.md. Every cryptographic step is CryptoKit's or swift-crypto's; this type frames
/// bytes, pads and binds.
///
/// Parsing reads the header only, so a router can see whom a box is for without any key.
public struct SealedBox: Sendable {
  /// The box layout this build reads and writes.
  public static let version: UInt16 = 1
  public static let maximumRecipients = 16
  /// Plaintexts are padded to a multiple of this many bytes, so a box shows only a size bucket.
  public static let bucketCount = 1024
  static let lengthPrefixCount = 4
  static let prekeyIDCount = 16
  package static let encapsulationCount = 1120
  static let contentKeyCount = 32
  package static let tagCount = 16
  static let nonceCount = 12
  static let wrappedKeyCount = contentKeyCount + tagCount
  /// Also the suite of a session's two contexts (docs/spec/session.md).
  package static let ciphersuite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256

  /// One recipient's entry, in the box's order.
  public struct Recipient: Sendable {
    /// The recipient's roster id.
    public let id: String
    /// The unique id of the prekey object the content key is wrapped to.
    public let prekeyID: UUID
    let encapsulation: Data
    let wrappedKey: Data
  }

  /// The fleet suite the box was sealed under; checked against the roster's `minimum_suite` when opened.
  public let suite: SignatureSuite
  /// In ascending byte order of id, each id once.
  public let recipients: [Recipient]
  let content: Data
  /// The bytes from the version through the last recipient: what the content is bound to.
  let header: Data

  private init(suite: SignatureSuite, recipients: [Recipient], content: Data, header: Data) {
    self.suite = suite
    self.recipients = recipients
    self.content = content
    self.header = header
  }

  /// Parses strictly: the version, a recipient count of 1 to 16, ids in ascending byte order and each once, exact
  /// lengths for the suite, and no trailing bytes. Everything is a refusal, never a trap.
  public init(parsing data: Data) throws(SealedBoxRejection) {
    var reader = ByteReader(data)
    guard reader.read(UInt16.self) == Self.version, let suite = reader.read(UInt16.self),
      let count = reader.read(UInt8.self), (1...Self.maximumRecipients).contains(Int(count))
    else { throw .invalidSealedPayload }
    var recipients: [Recipient] = []
    for _ in 0..<count {
      guard let id = reader.readToken(), let prekeyID = reader.read(count: Self.prekeyIDCount),
        let encapsulation = reader.readLong(), let wrappedKey = reader.readLong()
      else { throw .invalidSealedPayload }
      if let previous = recipients.last, !Self.precedes(previous.id, id) { throw .invalidSealedPayload }
      recipients.append(
        Recipient(
          id: id, prekeyID: UUID(bytes: prekeyID), encapsulation: encapsulation, wrappedKey: wrappedKey))
    }
    let headerCount = reader.consumedCount
    guard let content = reader.readLong(), reader.isAtEnd else { throw .invalidSealedPayload }
    // The rest of the layout belongs to the suite, so an unknown one is named before its lengths are judged.
    let boxSuite = SignatureSuite(rawValue: suite)
    guard SignatureSuite.supported.contains(boxSuite) else { throw .unknownSuite }
    guard
      recipients.allSatisfy({
        $0.encapsulation.count == Self.encapsulationCount && $0.wrappedKey.count == Self.wrappedKeyCount
      }),
      Self.isContentCount(content.count)
    else { throw .invalidSealedPayload }
    self.init(
      suite: boxSuite, recipients: recipients, content: content, header: Data(data.prefix(headerCount)))
  }

  public var encoded: Data { header + Self.long(content) }

  /// Seals `payload` to each recipient's prekey under `binding`: one fresh content key encrypts the padded payload
  /// once, and each recipient gets that key wrapped to its prekey. Recipients may come in any order.
  public static func seal(
    _ payload: Data, to recipients: [SealRecipient], binding: SealBinding
  ) throws(SealingError) -> Data {
    guard let plaintext = padded(payload) else { throw .payloadTooLarge }
    return try seal(plaintext: plaintext, to: recipients, binding: binding)
  }

  /// Seals an already padded plaintext. Internal so tests can build boxes whose padding is wrong.
  static func seal(
    plaintext: Data, to recipients: [SealRecipient], binding: SealBinding
  ) throws(SealingError) -> Data {
    guard !recipients.isEmpty else { throw .noRecipients }
    guard recipients.count <= maximumRecipients else { throw .tooManyRecipients }
    let sorted = recipients.sorted { precedes($0.id, $1.id) }
    guard zip(sorted, sorted.dropFirst()).allSatisfy({ precedes($0.id, $1.id) }) else {
      throw .duplicateRecipient
    }
    guard sorted.allSatisfy({ Token.isValid($0.id) }) else { throw .sealingFailed }
    guard let encodedBinding = binding.encoded else { throw .invalidBinding }

    let contentKey = SymmetricKey(size: .bits256)
    let entries: [Recipient]
    do {
      // Wrapped straight from the key's own buffer, so no copy of the key outlives this call.
      entries = try contentKey.withUnsafeBytes { keyBytes in
        try sorted.map { recipient in
          let context = binding.wrapContext(
            encodedBinding, recipient: recipient.id, prekeyID: recipient.prekeyID)
          var sender = try HPKE.Sender(
            recipientKey: recipient.publicKey, ciphersuite: ciphersuite, info: context)
          let wrappedKey = try sender.seal(keyBytes, authenticating: context)
          return Recipient(
            id: recipient.id, prekeyID: recipient.prekeyID, encapsulation: sender.encapsulatedKey,
            wrappedKey: wrappedKey)
        }
      }
    } catch {
      throw .sealingFailed
    }
    let header = encodeHeader(suite: .compositeMLDSA65ECDSAP256, recipients: entries)
    let sealed: AES.GCM.SealedBox
    do {
      sealed = try AES.GCM.seal(
        plaintext, using: contentKey, authenticating: binding.contentContext(encodedBinding, header: header))
    } catch {
      throw .sealingFailed
    }
    guard let content = sealed.combined, UInt32(exactly: content.count) != nil else { throw .sealingFailed }
    return header + long(content)
  }

  /// Whether HPKE will encapsulate to `publicKey`. The library applies the KEM's own key checks there, not when
  /// the key is parsed, so a prekey that fails them would make every box sealed to it fail.
  static func canSeal(to publicKey: XWingMLKEM768X25519.PublicKey) -> Bool {
    (try? HPKE.Sender(recipientKey: publicKey, ciphersuite: ciphersuite, info: Data())) != nil
  }

  /// Opens the box as `recipient`, in this order: the suite floor, the opener among the recipients, its prekey
  /// held, the wrap and content under `binding`, then the padding. `privateKey` gives the private prekey held for
  /// a prekey id, or nil.
  public func open(
    as recipient: String, binding: SealBinding, minimumSuite: SignatureSuite,
    privateKey: (UUID) -> PrekeyPrivateKey?
  ) throws(SealedBoxRejection) -> Data {
    guard suite >= minimumSuite else { throw .suiteBelowFloor }
    guard let entry = recipients.first(where: { $0.id.utf8.elementsEqual(recipient.utf8) }) else {
      throw .notARecipient
    }
    guard let key = privateKey(entry.prekeyID) else { throw .prekeyNotHeld }
    guard let encodedBinding = binding.encoded else { throw .unsealFailed }
    let context = binding.wrapContext(encodedBinding, recipient: entry.id, prekeyID: entry.prekeyID)
    let plaintext: Data
    do {
      var opener = try HPKE.Recipient(
        privateKey: key.xwing, ciphersuite: Self.ciphersuite, info: context,
        encapsulatedKey: entry.encapsulation)
      let keyBytes = try opener.open(entry.wrappedKey, authenticating: context)
      guard keyBytes.count == Self.contentKeyCount else { throw SealedBoxRejection.unsealFailed }
      plaintext = try AES.GCM.open(
        AES.GCM.SealedBox(combined: content), using: SymmetricKey(data: keyBytes),
        authenticating: binding.contentContext(encodedBinding, header: header))
    } catch {
      throw .unsealFailed
    }
    return try Self.unpadded(plaintext)
  }

  // MARK: Layout

  /// `u32 length || payload || zero bytes`, the zeros up to the next multiple of ``bucketCount``; nil when the
  /// content would not fit its `u32` length. Session frames are padded the same way (docs/spec/session.md).
  package static func padded(_ payload: Data) -> Data? {
    guard let padded = paddedCount(forPayloadCount: payload.count) else { return nil }
    var plaintext = Data(capacity: padded)
    plaintext.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) })
    plaintext.append(payload)
    plaintext.append(Data(count: padded - plaintext.count))
    return plaintext
  }

  /// The length of ``padded(_:)``'s result for a payload of `count` bytes.
  package static func paddedCount(forPayloadCount count: Int) -> Int? {
    let (unpadded, overflow) = count.addingReportingOverflow(lengthPrefixCount)
    guard count >= 0, !overflow else { return nil }
    let padded = (unpadded / bucketCount + (unpadded % bucketCount == 0 ? 0 : 1)) * bucketCount
    guard padded <= maximumPlaintextCount else { return nil }
    return padded
  }

  /// The largest padded plaintext whose content (nonce, ciphertext, tag) fits a `u32` length.
  static let maximumPlaintextCount = (Int(UInt32.max) - nonceCount - tagCount) / bucketCount * bucketCount

  /// The payload, once its length and padding check out: the padding is the shortest that reaches a multiple of
  /// ``bucketCount``, and all zeros.
  package static func unpadded(_ plaintext: Data) throws(SealedBoxRejection) -> Data {
    var reader = ByteReader(plaintext)
    guard let length = reader.read(UInt32.self), let payload = reader.read(count: Int(length)),
      paddedCount(forPayloadCount: payload.count) == plaintext.count,
      let padding = reader.read(count: plaintext.count - lengthPrefixCount - payload.count),
      padding.allSatisfy({ $0 == 0 })
    else { throw .invalidPadding }
    return payload
  }

  /// Nonce, ciphertext of a padded plaintext of at least one bucket, and tag.
  private static func isContentCount(_ count: Int) -> Bool {
    let plaintext = count - nonceCount - tagCount
    return plaintext >= bucketCount && plaintext % bucketCount == 0
  }

  private static func encodeHeader(suite: SignatureSuite, recipients: [Recipient]) -> Data {
    var writer = ByteWriter()
    writer.append(version)
    writer.append(suite.rawValue)
    writer.append(UInt8(recipients.count))
    for recipient in recipients {
      writer.appendShort(Data(recipient.id.utf8))
      writer.append(recipient.prekeyID.bytes)
      writer.appendLong(recipient.encapsulation)
      writer.appendLong(recipient.wrappedKey)
    }
    return writer.bytes
  }

  private static func long(_ data: Data) -> Data {
    var writer = ByteWriter()
    writer.appendLong(data)
    return writer.bytes
  }

  /// Ids are ordered by their bytes, never as text.
  private static func precedes(_ first: String, _ second: String) -> Bool {
    first.utf8.lexicographicallyPrecedes(second.utf8)
  }
}
