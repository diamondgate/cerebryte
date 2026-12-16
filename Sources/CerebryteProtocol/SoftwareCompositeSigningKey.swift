import Crypto
import Foundation

/// A composite signing key held in process memory, for hosts without a Secure Enclave.
///
/// It is never persisted: the key exists only in this process, in this value and any copies of it.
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

// Keeps key material out of logs, string interpolation and dump().
extension SoftwareCompositeSigningKey: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  public var description: String { "SoftwareCompositeSigningKey(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}
