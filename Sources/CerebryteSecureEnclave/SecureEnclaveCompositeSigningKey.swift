#if canImport(CryptoKit)
  import CerebryteProtocol
  import CryptoKit
  import Foundation

  /// A composite signing key whose ML-DSA-65 and P-256 halves are both held in this Mac's Secure Enclave. The
  /// private halves never leave it: what the process holds are blobs that only this Secure Enclave can use, and
  /// only for signing. The roster records both halves as `hardware`.
  ///
  /// The worker service creates its own key, never a command run in a login session, so the key file is the
  /// service's own from the start. No access-control condition is set, so signing needs no user presence, and any
  /// process running as the same user that can read the blobs can sign with them. What keeps the key from a copy
  /// of the blobs is that they are of no use off this Mac's Secure Enclave.
  public struct SecureEnclaveCompositeSigningKey: CompositeSigningKey {
    private typealias Scheme = MLDSA65ECDSAP256SHA512

    private let mldsa: SecureEnclave.MLDSA65.PrivateKey
    private let ecdsa: SecureEnclave.P256.Signing.PrivateKey
    public let publicKey: CompositePublicKey

    /// Whether this Mac has a Secure Enclave. A virtual machine has none.
    public static var isAvailable: Bool { SecureEnclave.isAvailable }

    /// Generates both halves fresh in the Secure Enclave; RFC 10073 §3.1 forbids reusing component key material.
    /// CryptoKit's default access control: usable once the Mac has been unlocked after boot, so a service can sign
    /// with no one logged in, with no further condition, and never on another device.
    public init() throws(CompositeSignatureError) {
      do {
        try self.init(
          mldsa: try SecureEnclave.MLDSA65.PrivateKey(), ecdsa: try SecureEnclave.P256.Signing.PrivateKey())
      } catch {
        throw .keyGenerationFailed
      }
    }

    /// Takes back the key whose blobs these are. CryptoKit stops the process, rather than throwing, on some blobs
    /// that are not its own of that kind, so callers pass only blobs this key wrote out, checked first.
    init(mldsaBlob: Data, ecdsaBlob: Data) throws(CompositeSignatureError) {
      do {
        try self.init(
          mldsa: try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: mldsaBlob),
          ecdsa: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: ecdsaBlob))
      } catch {
        throw .malformedPrivateKey
      }
    }

    private init(
      mldsa: SecureEnclave.MLDSA65.PrivateKey, ecdsa: SecureEnclave.P256.Signing.PrivateKey
    ) throws(CompositeSignatureError) {
      self.mldsa = mldsa
      self.ecdsa = ecdsa
      publicKey = try CompositePublicKey(
        rawRepresentation: mldsa.publicKey.rawRepresentation + ecdsa.publicKey.x963Representation)
    }

    var mldsaBlob: Data { mldsa.dataRepresentation }
    var ecdsaBlob: Data { ecdsa.dataRepresentation }

    /// RFC 10073 §3.2, as ``SoftwareCompositeSigningKey`` signs: ML-DSA with the scheme's label as its context, and
    /// ECDSA over SHA-256 of the message representative.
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

  // Keeps the blobs out of logs, string interpolation and dump().
  extension SecureEnclaveCompositeSigningKey: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
  {
    public var description: String { "SecureEnclaveCompositeSigningKey(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
  }
#endif
