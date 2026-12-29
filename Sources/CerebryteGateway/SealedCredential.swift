import CerebryteProtocol
import CerebryteStorage
import CryptoKit
import Foundation

/// The gateway's credential at rest, for development fleets until the vault holds it (docs/spec/gateway.md,
/// "Credential"): sealed to a P-256 key-agreement key in this Mac's Secure Enclave, with only standard constructions.
/// An ephemeral P-256 key agrees a secret with the Secure Enclave key, HKDF-SHA256 derives a 256-bit key from it
/// under fixed labels, and AES-GCM seals the value under that key, authenticating the file's tag and both public
/// keys. Sealing needs only the Secure Enclave key's public half, so `credential set` never asks the Secure Enclave
/// for anything: only the gateway, which made the key, opens the file.
enum SealedCredential {
  /// The first bytes of `credential.sealed`.
  static let tag = Data("cerebryte-gateway-credential-v1\n".utf8)
  /// HKDF's salt and info: `short`-encoded labels, as every engine label is.
  static let salt = short("cerebryte/v1/gateway-credential/salt")
  static let info = short("cerebryte/v1/gateway-credential/key")

  private static let publicKeyCount = 65
  private static let nonceCount = 12
  private static let tagCount = 16
  /// The longest `credential.sealed` there is: the longest credential, sealed.
  static let sizeLimit = tag.count + publicKeyCount + nonceCount + ModelCredential.maximumCount + tagCount

  /// `credential.sealed` for `credential`, sealed to `recipient` under a fresh ephemeral key:
  ///
  /// ```
  /// tag || ephemeral public key (X9.63, 65 bytes) || AES-GCM nonce (12) || ciphertext || GCM tag (16)
  /// ```
  static func seal(_ credential: ModelCredential, to recipient: P256.KeyAgreement.PublicKey) throws -> Data {
    let ephemeral = P256.KeyAgreement.PrivateKey()
    let key = symmetricKey(try ephemeral.sharedSecretFromKeyAgreement(with: recipient))
    let header = tag + ephemeral.publicKey.x963Representation
    let box = try credential.withValue { value in
      try AES.GCM.seal(value, using: key, authenticating: header + recipient.x963Representation)
    }
    guard let combined = box.combined else { throw CryptoKitError.incorrectParameterSize }
    return header + combined
  }

  /// The credential `contents` holds, opened with `key`; nil for a file of another form, one sealed to another key,
  /// one altered in any byte, or one whose value is not a credential.
  static func open(_ contents: Data, with key: some CredentialOpeningKey) -> ModelCredential? {
    let bytes = [UInt8](contents)
    let headerCount = tag.count + publicKeyCount
    guard bytes.count >= headerCount + nonceCount + 1 + tagCount, bytes.count <= sizeLimit,
      bytes.starts(with: tag),
      let ephemeral = try? P256.KeyAgreement.PublicKey(x963Representation: bytes[tag.count..<headerCount]),
      let secret = try? key.sharedSecret(with: ephemeral),
      let box = try? AES.GCM.SealedBox(combined: bytes[headerCount...]),
      var value = try? AES.GCM.open(
        box, using: symmetricKey(secret),
        authenticating: Data(bytes[..<headerCount]) + key.publicKey.x963Representation)
    else { return nil }
    defer { value.resetBytes(in: 0..<value.count) }
    return ModelCredential(value)
  }

  /// HKDF-SHA256 over the agreed secret, under the fixed salt and info.
  private static func symmetricKey(_ secret: SharedSecret) -> SymmetricKey {
    secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 32)
  }

  private static func short(_ label: String) -> Data {
    var writer = ByteWriter()
    writer.appendShort(Data(label.utf8))
    return writer.bytes
  }
}

/// A key that opens a sealed credential: the Secure Enclave key in the gateway, a software key in tests.
protocol CredentialOpeningKey {
  var publicKey: P256.KeyAgreement.PublicKey { get }
  func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret
}

extension CredentialOpeningKey {
  func sharedSecret(with ephemeral: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
    try sharedSecretFromKeyAgreement(with: ephemeral)
  }
}

extension SecureEnclave.P256.KeyAgreement.PrivateKey: CredentialOpeningKey {}

/// `credential-key`: the gateway's P-256 key-agreement key in this Mac's Secure Enclave, which the gateway makes
/// itself, since a Secure Enclave key works only for the kind of process that made it:
///
/// ```
/// tag || u32 length || Secure Enclave blob || public key (X9.63, 65 bytes) || SHA-256 of everything before it
/// ```
///
/// The blob is of no use off this Mac's Secure Enclave. CryptoKit stops the process on some blobs that are not its
/// own, so the tag, the length and the digest are checked before the blob reaches it, as the node key's file is,
/// and the key it gives back must have the public key recorded beside it.
enum CredentialKeyFile {
  static let tag = Data("cerebryte-gateway-credential-key-v1\n".utf8)
  /// The blob, at most: well above what the Secure Enclave writes.
  private static let blobLimit = 16 << 10
  private static let publicKeyCount = 65
  private static let digestCount = 32
  private static var sizeLimit: Int { tag.count + 4 + blobLimit + publicKeyCount + digestCount }

  /// Makes a key in the Secure Enclave and writes it to `path`, whole or not at all; nothing is replaced.
  static func create(at path: String) throws(CredentialFileError) {
    let key: SecureEnclave.P256.KeyAgreement.PrivateKey
    do {
      key = try SecureEnclave.P256.KeyAgreement.PrivateKey()
    } catch {
      throw .keyUnusable("the Secure Enclave made no key")
    }
    try write(blob: key.dataRepresentation, publicKey: key.publicKey, at: path)
  }

  /// Writes the file of `blob` and `publicKey` to `path`, whole or not at all; nothing is replaced.
  static func write(blob: Data, publicKey: P256.KeyAgreement.PublicKey, at path: String)
    throws(CredentialFileError)
  {
    guard (1...blobLimit).contains(blob.count) else {
      throw .keyUnusable("the Secure Enclave's blob is too long")
    }
    var contents = tag
    contents.append(contentsOf: withUnsafeBytes(of: UInt32(blob.count).bigEndian) { Array($0) })
    contents.append(blob)
    contents.append(publicKey.x963Representation)
    contents.append(contentsOf: SHA256.hash(data: contents))
    do {
      try OwnerOnlyPath.writeNew(path, contents: contents)
    } catch {
      throw .storage(error)
    }
  }

  /// The key's public half, read from the file and checked, without asking the Secure Enclave for anything.
  static func publicKey(at path: String) throws(CredentialFileError) -> P256.KeyAgreement.PublicKey {
    try parse(at: path).publicKey
  }

  /// The key, taken back by the Secure Enclave from its blob, once the file is checked.
  static func load(at path: String) throws(CredentialFileError) -> SecureEnclave.P256.KeyAgreement.PrivateKey
  {
    let parts = try parse(at: path)
    guard let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: parts.blob),
      key.publicKey.x963Representation == parts.publicKey.x963Representation
    else { throw .keyUnusable("the Secure Enclave does not take back the key the file holds") }
    return key
  }

  /// The blob and public key of the file at `path`, when its tag, length and digest are right.
  private static func parse(at path: String) throws(CredentialFileError) -> (
    blob: Data, publicKey: P256.KeyAgreement.PublicKey
  ) {
    let read: Data?
    do {
      read = try OwnerOnlyPath.contents(of: path, limit: sizeLimit)
    } catch .io(_, errno: ENOENT) {
      throw .noKey
    } catch {
      throw .storage(error)
    }
    guard let read else { throw .keyUnusable("credential-key is not a key file") }
    let bytes = [UInt8](read)
    guard bytes.count > tag.count + 4 + digestCount, bytes.starts(with: tag) else {
      throw .keyUnusable("credential-key is not a key file")
    }
    let body = bytes[..<(bytes.count - digestCount)]
    guard Data(SHA256.hash(data: body)) == Data(bytes[(bytes.count - digestCount)...]) else {
      throw .keyUnusable("credential-key is damaged")
    }
    let count = bytes[tag.count..<(tag.count + 4)].reduce(0) { $0 << 8 | Int($1) }
    let start = tag.count + 4
    guard (1...blobLimit).contains(count), body.count - start - count == publicKeyCount,
      let publicKey = try? P256.KeyAgreement.PublicKey(
        x963Representation: bytes[(start + count)..<body.count])
    else { throw .keyUnusable("credential-key is not a key file") }
    return (Data(bytes[start..<(start + count)]), publicKey)
  }
}

/// Why a credential file could not be written, read or removed. No case says anything of the credential.
package enum CredentialFileError: Error, Equatable, CustomStringConvertible {
  /// There is no `credential-key` yet: the gateway makes it.
  case noKey
  /// `credential-key` cannot be used, for the reason given.
  case keyUnusable(String)
  case storage(StorageError)
  /// The credential could not be sealed.
  case sealing

  package var description: String {
    switch self {
    case .noKey:
      "no_credential_key: start cerebryte-gateway run on this state directory once: it makes its key, then "
        + "stops with credential_missing"
    case .keyUnusable(let reason): "credential_key_unusable: \(reason)"
    case .storage(let error): "storage: \(error)"
    case .sealing: "sealing_failed: the credential could not be sealed"
    }
  }
}

/// The credential's files in a gateway's state directory: `credential-key` and `credential.sealed`.
package enum CredentialFiles {
  static func keyPath(in stateDirectory: String) -> String { "\(stateDirectory)/credential-key" }
  static func sealedPath(in stateDirectory: String) -> String { "\(stateDirectory)/credential.sealed" }

  /// Seals `credential` to the state directory's key and puts it in place of any credential there: written beside
  /// it, then renamed over it, so a reader finds the old file or the new one.
  package static func write(_ credential: ModelCredential, in stateDirectory: String)
    throws(CredentialFileError)
  {
    do {
      try OwnerOnlyPath.checkDirectory(stateDirectory)
    } catch {
      throw .storage(error)
    }
    let recipient = try CredentialKeyFile.publicKey(at: keyPath(in: stateDirectory))
    let sealed: Data
    do {
      sealed = try SealedCredential.seal(credential, to: recipient)
    } catch {
      throw .sealing
    }
    do {
      try OwnerOnlyPath.replace(sealedPath(in: stateDirectory), contents: sealed)
    } catch {
      throw .storage(error)
    }
  }

  /// Removes the sealed credential and the key that opens it, each only when it is an owner-only file, never a link.
  /// Either missing is no error.
  package static func remove(in stateDirectory: String) throws(CredentialFileError) {
    for path in [sealedPath(in: stateDirectory), keyPath(in: stateDirectory)] {
      do {
        let identity = try OwnerOnlyPath.contentsAndIdentity(of: path, limit: 0).identity
        try OwnerOnlyPath.remove(path, ifStill: identity)
      } catch .io(_, errno: ENOENT) {
        continue
      } catch {
        throw .storage(error)
      }
    }
  }
}

/// The credential the gateway sends with, read from its state directory each time it is asked: once as it starts,
/// and once more when the provider refuses it. With no sealed credential there, it makes its Secure Enclave key, if
/// it has none, so that `credential set` can seal one to it.
public struct SealedCredentialSource: CredentialSource {
  public let stateDirectory: String

  public init(stateDirectory: String) { self.stateDirectory = stateDirectory }

  public func read() throws(CredentialReadError) -> ModelCredential {
    let keyPath = CredentialFiles.keyPath(in: stateDirectory)
    let sealed: Data?
    do {
      sealed = try OwnerOnlyPath.contents(
        of: CredentialFiles.sealedPath(in: stateDirectory), limit: SealedCredential.sizeLimit)
    } catch .io(_, errno: ENOENT) {
      try makeKeyIfNone(at: keyPath)
      throw .missing
    } catch {
      throw .unreadable(detail: "credential.sealed: \(error)")
    }
    guard let sealed else { throw .unreadable(detail: "credential.sealed is not a sealed credential") }
    let key: SecureEnclave.P256.KeyAgreement.PrivateKey
    do {
      key = try CredentialKeyFile.load(at: keyPath)
    } catch {
      throw .unreadable(detail: "\(error)")
    }
    guard let credential = SealedCredential.open(sealed, with: key) else {
      throw .unreadable(detail: "credential.sealed does not open with this gateway's key")
    }
    return credential
  }

  private func makeKeyIfNone(at path: String) throws(CredentialReadError) {
    do {
      _ = try CredentialKeyFile.publicKey(at: path)
    } catch .noKey {
      do {
        try CredentialKeyFile.create(at: path)
      } catch {
        throw .unreadable(detail: "\(error)")
      }
    } catch {
      throw .unreadable(detail: "\(error)")
    }
  }
}
