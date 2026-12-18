import Crypto
import Foundation

/// A composite signing key held in process memory, for hosts without a Secure Enclave.
///
/// The only ways to persist one are ``DevelopmentSigningKeyFile``, for the development signing key, and
/// ``NodeKeyFile``, for a worker node's identity key.
public struct SoftwareCompositeSigningKey: CompositeSigningKey {
  private typealias Scheme = MLDSA65ECDSAP256SHA512

  private let mldsa: MLDSA65.PrivateKey
  private let ecdsa: P256.Signing.PrivateKey

  /// Generates both component keys fresh; RFC 10073 §3.1 forbids reusing component key material.
  public init() throws(CompositeSignatureError) {
    do {
      mldsa = try MLDSA65.PrivateKey()
    } catch {
      throw .keyGenerationFailed
    }
    ecdsa = P256.Signing.PrivateKey()
  }

  /// ML-DSA-65 integrity-checked representation (32-byte seed and SHA3-256 of the public key, 64 bytes)
  /// followed by the 32-byte P-256 scalar. Internal: only the key files write it out.
  static let privateKeyRepresentationCount = 96

  init(privateKeyRepresentation bytes: Data) throws(CompositeSignatureError) {
    guard bytes.count == Self.privateKeyRepresentationCount else { throw .malformedPrivateKey }
    do {
      mldsa = try MLDSA65.PrivateKey(integrityCheckedRepresentation: bytes.prefix(64))
      ecdsa = try P256.Signing.PrivateKey(rawRepresentation: bytes.suffix(32))
    } catch {
      throw .malformedPrivateKey
    }
  }

  var privateKeyRepresentation: Data { mldsa.integrityCheckedRepresentation + ecdsa.rawRepresentation }

  public var publicKey: CompositePublicKey {
    CompositePublicKey(mldsa: mldsa.publicKey, ecdsa: ecdsa.publicKey)
  }

  /// RFC 10073 §3.2. ML-DSA signing is hedged and ECDSA randomized, so each call returns different bytes.
  public func signature(
    for message: some DataProtocol, context: some DataProtocol
  ) throws(CompositeSignatureError) -> Data {
    let representative = try Scheme.messageRepresentative(for: message, context: context)
    do {
      return Scheme.serializeSignature(
        mldsa: try mldsa.signature(for: representative, context: Scheme.label),
        ecdsa: try ecdsa.signature(for: representative))
    } catch {
      throw .signingFailed
    }
  }
}

extension SoftwareCompositeSigningKey: TaggedSecret {
  package static var representationCount: Int { privateKeyRepresentationCount }

  package static func generate() throws -> SoftwareCompositeSigningKey { try SoftwareCompositeSigningKey() }

  package init(representation: Data) throws { try self.init(privateKeyRepresentation: representation) }

  package var representation: Data { privateKeyRepresentation }
}

// Keeps key material out of logs, string interpolation and dump().
extension SoftwareCompositeSigningKey: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  public var description: String { "SoftwareCompositeSigningKey(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}
