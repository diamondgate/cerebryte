import CerebryteProtocol
import CerebryteStorage
import CryptoKit
import Foundation

/// The gateway's credential at rest, for development fleets until the vault holds it (docs/spec/gateway.md,
/// "Credential"): sealed to a P-256 key-agreement key in this Mac's Secure Enclave, with only standard constructions.
/// An ephemeral P-256 key agrees a secret with the Secure Enclave key, HKDF-SHA256 derives a 256-bit key from it
/// under fixed labels, and AES-GCM seals the value under that key, authenticating the file's tag and both public
/// keys. Sealing needs only the Secure Enclave key's public half, so `credential set` never asks the Secure Enclave
/// for anything. The key has the Secure Enclave's default access control, so any process running as the gateway's
/// user, or as root, that can read both files can open the credential: the wrap keeps it from copies of the files
/// taken off this Mac, in a backup or on a disk taken out, and the files' owner-only modes keep it from other
/// users.
enum SealedCredential {
  /// The first bytes of `credential.sealed`.
  static let tag = Data("cerebryte-gateway-credential-v1\n".utf8)
  /// HKDF's salt and info: `short`-encoded labels, as every engine label is.
  static let salt = short("cerebryte/v1/gateway-credential/salt")
  static let info = short("cerebryte/v1/gateway-credential/key")

  private static let publicKeyCount = 65
  private static let nonceCount = 12
  private static let tagCount = 16
  /// What is sealed: the value's length as a 2-byte big-endian integer, the value, and zero bytes after it up to the
  /// longest credential, so every sealed file has the one size, and none tells the length of its value.
  static let plaintextCount = 2 + ModelCredential.maximumCount
  /// The size of every `credential.sealed`.
  static let size = tag.count + publicKeyCount + nonceCount + plaintextCount + tagCount

  /// `credential.sealed` for `credential`, sealed to `recipient` under a fresh ephemeral key:
  ///
  /// ```
  /// tag || ephemeral public key (X9.63, 65 bytes) || AES-GCM nonce (12) || ciphertext (4098) || GCM tag (16)
  /// ```
  static func seal(_ credential: ModelCredential, to recipient: P256.KeyAgreement.PublicKey) throws -> Data {
    let ephemeral = P256.KeyAgreement.PrivateKey()
    let key = symmetricKey(try ephemeral.sharedSecretFromKeyAgreement(with: recipient))
    let header = tag + ephemeral.publicKey.x963Representation
    let box = try credential.withValue { value in
      var plaintext = [UInt8](repeating: 0, count: plaintextCount)
      defer { plaintext.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
      plaintext[0] = UInt8(value.count >> 8)
      plaintext[1] = UInt8(value.count & 0xFF)
      plaintext.replaceSubrange(2..<(2 + value.count), with: value)
      return try AES.GCM.seal(plaintext, using: key, authenticating: header + recipient.x963Representation)
    }
    guard let combined = box.combined else { throw CryptoKitError.incorrectParameterSize }
    return header + combined
  }

  /// The credential `contents` holds, opened with `key`; nil for a file of another form or size, one sealed to
  /// another key, one altered in any byte, or one whose length, padding or value is not a credential's.
  static func open(_ contents: Data, with key: some CredentialOpeningKey) -> ModelCredential? {
    let bytes = [UInt8](contents)
    let headerCount = tag.count + publicKeyCount
    guard bytes.count == size, bytes.starts(with: tag),
      let ephemeral = try? P256.KeyAgreement.PublicKey(x963Representation: bytes[tag.count..<headerCount]),
      let secret = try? key.sharedSecret(with: ephemeral),
      let box = try? AES.GCM.SealedBox(combined: bytes[headerCount...]),
      var value = try? AES.GCM.open(
        box, using: symmetricKey(secret),
        authenticating: Data(bytes[..<headerCount]) + key.publicKey.x963Representation)
    else { return nil }
    defer { value.resetBytes(in: 0..<value.count) }
    guard value.count == plaintextCount else { return nil }
    let count = Int(value[value.startIndex]) << 8 | Int(value[value.startIndex + 1])
    let end = value.startIndex + 2 + count
    guard count <= ModelCredential.maximumCount, value[end...].allSatisfy({ $0 == 0 }) else { return nil }
    return ModelCredential(value[(value.startIndex + 2)..<end])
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
/// itself as it first starts:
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
  /// There is a `credential.sealed`, but not the `credential-key` it was sealed to, so it opens no more.
  case sealedWithoutKey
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
    case .sealedWithoutKey:
      "no_credential_key: credential.sealed is there without the key it was sealed to: run cerebryte-gateway "
        + "credential remove, start cerebryte-gateway run once so it makes a new key, then credential set again"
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

  /// The public half of the state directory's key, which a credential is sealed to, once the directory and the key
  /// file are checked: read before the value is, so a value is never asked for that could not be sealed.
  package static func recipient(in stateDirectory: String) throws(CredentialFileError)
    -> P256.KeyAgreement.PublicKey
  {
    do {
      try checkDirectory(stateDirectory)
    } catch {
      throw .storage(error)
    }
    do {
      return try CredentialKeyFile.publicKey(at: keyPath(in: stateDirectory))
    } catch .noKey {
      throw isFile(at: sealedPath(in: stateDirectory)) ? .sealedWithoutKey : .noKey
    }
  }

  /// The state directory, checked as every state directory is (``OwnerOnlyPath/checkDirectory(_:)``), and each
  /// directory above it, from `/`: none may be open to the writes of others, its group's or everyone's, unless it is
  /// sticky, as `/tmp` is, and each must be owned by root or by `owner`, the gateway's user, so no other user can
  /// move or replace a directory on the way to the credential's files.
  static func checkDirectory(_ stateDirectory: String, owner: uid_t = geteuid()) throws(StorageError) {
    try OwnerOnlyPath.checkDirectory(stateDirectory)
    let absolute =
      stateDirectory.hasPrefix("/")
      ? stateDirectory : "\(FileManager.default.currentDirectoryPath)/\(stateDirectory)"
    var ancestors = ["/"]
    for component in absolute.split(separator: "/").dropLast() {
      ancestors.append((ancestors.count == 1 ? "" : ancestors[ancestors.count - 1]) + "/\(component)")
    }
    for ancestor in ancestors {
      var info = stat()
      guard lstat(ancestor, &info) == 0 else { throw .io(path: ancestor, errno: errno) }
      guard info.st_mode & 0o022 == 0 || info.st_mode & S_ISVTX != 0 else {
        throw .insecurePermissions(path: ancestor)
      }
      // As sshd's StrictModes: a directory another user owns, that user could move or replace beneath it.
      guard info.st_uid == 0 || info.st_uid == owner else { throw .wrongOwner(path: ancestor) }
    }
  }

  /// Whether anything is at `path`, a link or not.
  static func isFile(at path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
  }

  /// Seals `credential` to the state directory's key and puts it in place of any credential there: written beside
  /// it, then renamed over it, so a reader finds the old file or the new one.
  package static func write(_ credential: ModelCredential, in stateDirectory: String)
    throws(CredentialFileError)
  {
    let recipient = try recipient(in: stateDirectory)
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

  /// Removes the sealed credential and the key that opens it, from an owner-only state directory, each only when it
  /// is a regular file of `owner`, this user, whatever its mode, so a file a start refused for its mode can be
  /// removed. A symbolic link is refused, never followed. Either missing is no error.
  package static func remove(in stateDirectory: String, owner: uid_t = geteuid()) throws(CredentialFileError)
  {
    do {
      try checkDirectory(stateDirectory)
    } catch {
      throw .storage(error)
    }
    for path in [sealedPath(in: stateDirectory), keyPath(in: stateDirectory)] {
      var info = stat()
      guard lstat(path, &info) == 0 else {
        guard errno == ENOENT else { throw .storage(.io(path: path, errno: errno)) }
        continue
      }
      switch info.st_mode & S_IFMT {
      case S_IFREG: break
      case S_IFLNK: throw .storage(.symbolicLinkInPath(path: path))
      default: throw .storage(.notARegularFile(path: path))
      }
      guard info.st_uid == owner else { throw .storage(.wrongOwner(path: path)) }
      guard unlink(path) == 0 || errno == ENOENT else { throw .storage(.io(path: path, errno: errno)) }
    }
  }
}

/// The credential the gateway sends with, read from its state directory each time it is asked: once as it starts,
/// and once more when the provider refuses it. With no sealed credential there, it makes its Secure Enclave key, if
/// it has none, so that `credential set` can seal one to it.
public struct SealedCredentialSource: CredentialSource {
  public let stateDirectory: String

  public init(stateDirectory: String) { self.stateDirectory = stateDirectory }

  /// The state directory is checked each time, before either file is (``CredentialFiles/checkDirectory(_:)``).
  public func read() throws(CredentialReadError) -> ModelCredential {
    do {
      try CredentialFiles.checkDirectory(stateDirectory)
    } catch {
      throw .unreadable(detail: "state directory: \(error)")
    }
    let keyPath = CredentialFiles.keyPath(in: stateDirectory)
    let sealed: Data?
    do {
      sealed = try OwnerOnlyPath.contents(
        of: CredentialFiles.sealedPath(in: stateDirectory), limit: SealedCredential.size)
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
    } catch .noKey {
      throw .unreadable(detail: "\(CredentialFileError.sealedWithoutKey)")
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
