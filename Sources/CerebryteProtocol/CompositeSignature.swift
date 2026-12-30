import Crypto
import Foundation

/// Why a composite signature operation was refused. Verification reports failure by throwing, never by trapping.
public enum CompositeSignatureError: Error, Equatable, Sendable {
  /// The application context is longer than 255 bytes (RFC 10073 §3.2 and §3.3, step 1).
  case contextTooLong
  /// The bytes are not a canonical MLDSA65-ECDSA-P256-SHA512 public key.
  case malformedPublicKey
  /// The bytes are not a canonical MLDSA65-ECDSA-P256-SHA512 signature.
  case malformedSignature
  /// The signature is well formed, but at least one component does not verify.
  case invalidSignature
  /// Stored private key bytes are the wrong length or fail the component checks.
  case malformedPrivateKey
  /// A component key could not be generated (RFC 10073 §3.1, step 2).
  case keyGenerationFailed
  /// A component signer failed (RFC 10073 §3.2, step 5).
  case signingFailed
}

/// Produces RFC 10073 MLDSA65-ECDSA-P256-SHA512 signatures.
///
/// Signers differ only in where the component private keys live (process memory, Secure Enclave);
/// verification is always ``CompositePublicKey``.
public protocol CompositeSigningKey: Sendable {
  var publicKey: CompositePublicKey { get }

  /// Signs `message` bound to the application `context` (RFC 10073 §3.2). Callers put their domain
  /// separation, such as the object type, in `context`.
  func signature(
    for message: some DataProtocol, context: some DataProtocol
  ) throws(CompositeSignatureError) -> Data
}

/// RFC 10073 id-MLDSA65-ECDSA-P256-SHA512, OID 1.3.6.1.5.5.7.6.45 (§6): ML-DSA-65 and
/// ecdsa-with-SHA256 on secp256r1, with SHA-512 as the composite pre-hash.
package enum MLDSA65ECDSAP256SHA512 {
  /// ASCII "CompositeAlgorithmSignatures2025" (§2.2).
  static let prefix = Data("CompositeAlgorithmSignatures2025".utf8)
  /// Bound into M' and also passed to ML-DSA as its own context (§3.2, steps 2 and 4).
  package static let label = Data("COMPSIG-MLDSA65-ECDSA-P256-SHA512".utf8)
  /// len(ctx) is a single byte (§2.2).
  static let maximumContextCount = 255
  /// Fixed ML-DSA-65 sizes (§4, Table 1).
  static let mldsaPublicKeyCount = 1952
  static let mldsaSignatureCount = 3309
  /// A DER ECDSA-Sig-Value at most (§4): a SEQUENCE of two INTEGERs, each a P-256 scalar of 32 bytes and a sign byte.
  static let ecdsaSignatureMaximumCount = 2 + 2 * (2 + 33)
  /// A composite signature at most: mldsaSig || tradSig (§4.2).
  static let maximumSignatureCount = mldsaSignatureCount + ecdsaSignatureMaximumCount
  /// Uncompressed X9.62 point, leading 0x04 (§4).
  static let ecdsaPublicKeyCount = 65

  /// M' := Prefix || Label || len(ctx) || ctx || SHA-512(M) (§2.2; §3.2 and §3.3, steps 1–3).
  package static func messageRepresentative(
    for message: some DataProtocol, context: some DataProtocol
  ) throws(CompositeSignatureError) -> Data {
    guard context.count <= maximumContextCount else { throw .contextTooLong }
    var representative = prefix + label
    representative.append(UInt8(context.count))
    representative.append(contentsOf: context)
    representative.append(contentsOf: SHA512.hash(data: message))
    return representative
  }

  /// mldsaSig || tradSig, the ECDSA half DER-encoded as Ecdsa-Sig-Value (§4, §4.3).
  package static func serializeSignature(mldsa: Data, ecdsa: P256.Signing.ECDSASignature) -> Data {
    mldsa + ecdsa.derRepresentation
  }
}

/// An MLDSA65-ECDSA-P256-SHA512 composite verification key.
///
/// Verification is RFC 10073 §3.3 exactly: both components must verify, and a high-S ECDSA half is
/// accepted because the RFC accepts it. Signatures are therefore malleable, and recombining halves of two
/// signatures over the same message yields a third (§9.2.2). Never use signature bytes as, or hash them
/// into, an identifier: replay or deduplication keys, chain links, content addresses or cache keys.
/// Commit to the signed content and use the signed unique id instead.
public struct CompositePublicKey: Sendable {
  private typealias Scheme = MLDSA65ECDSAP256SHA512

  private let mldsa: MLDSA65.PublicKey
  private let ecdsa: P256.Signing.PublicKey

  init(mldsa: MLDSA65.PublicKey, ecdsa: P256.Signing.PublicKey) {
    self.mldsa = mldsa
    self.ecdsa = ecdsa
  }

  /// Parses mldsaPK || tradPK (RFC 10073 §4.1), accepting only the canonical 2017-byte encoding.
  public init(rawRepresentation: some DataProtocol) throws(CompositeSignatureError) {
    let bytes = Data(rawRepresentation)
    guard bytes.count == Scheme.mldsaPublicKeyCount + Scheme.ecdsaPublicKeyCount else {
      throw .malformedPublicKey
    }
    do {
      mldsa = try MLDSA65.PublicKey(rawRepresentation: bytes.prefix(Scheme.mldsaPublicKeyCount))
      ecdsa = try P256.Signing.PublicKey(x963Representation: bytes.dropFirst(Scheme.mldsaPublicKeyCount))
    } catch {
      throw .malformedPublicKey
    }
    // A library may tolerate other point forms; only bytes that re-encode identically are canonical.
    guard self.rawRepresentation == bytes else { throw .malformedPublicKey }
  }

  /// mldsaPK || tradPK (RFC 10073 §4.1).
  public var rawRepresentation: Data {
    mldsa.rawRepresentation + ecdsa.x963Representation
  }

  /// Returns normally only if both components verify (RFC 10073 §3.3).
  public func verify(
    _ signature: some DataProtocol, for message: some DataProtocol, context: some DataProtocol
  ) throws(CompositeSignatureError) {
    let representative = try Scheme.messageRepresentative(for: message, context: context)
    let bytes = Data(signature)
    let mldsaSignature = bytes.prefix(Scheme.mldsaSignatureCount)
    let ecdsaDER = bytes.dropFirst(Scheme.mldsaSignatureCount)
    // §4 requires DER; a parser that tolerates BER or padding would otherwise admit extra encodings.
    guard mldsaSignature.count == Scheme.mldsaSignatureCount,
      let ecdsaSignature = try? P256.Signing.ECDSASignature(derRepresentation: ecdsaDER),
      ecdsaSignature.derRepresentation == ecdsaDER
    else { throw .malformedSignature }
    // P-256 isValidSignature(_:for:) hashes with SHA-256, as ecdsa-with-SHA256 requires (§6).
    guard mldsa.isValidSignature(mldsaSignature, for: representative, context: Scheme.label),
      ecdsa.isValidSignature(ecdsaSignature, for: representative)
    else { throw .invalidSignature }
  }
}
