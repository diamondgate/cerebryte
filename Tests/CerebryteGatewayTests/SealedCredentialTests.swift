import CerebryteStorage
import CerebryteTestSupport
import CryptoKit
import Foundation
import Testing

@testable import CerebryteGateway

// The credential at rest (docs/spec/gateway.md, "Credential"). The sealed file's form is checked with a software key,
// so CI covers it; only the hardware tests reach this Mac's Secure Enclave.

extension Tag {
  /// Needs this Mac's Secure Enclave. Opt in with `CEREBRYTE_HARDWARE_TESTS=1`; never run in CI.
  @Tag static var hardware: Self
}

/// Hardware tests run only when asked for, on a Mac with a Secure Enclave. Their keys have no access condition, so
/// no prompt appears, and are kept only as blobs in a temporary directory.
private let hardwareTestsEnabled =
  ProcessInfo.processInfo.environment["CEREBRYTE_HARDWARE_TESTS"] == "1" && SecureEnclave.isAvailable

extension P256.KeyAgreement.PrivateKey: CredentialOpeningKey {}

private func credential(_ value: String = fakeCredential) throws -> ModelCredential {
  try #require(ModelCredential(Data(value.utf8)))
}

private func value(of credential: ModelCredential?) -> String? { credential?.headerValue }

/// A key file of `key`'s public half beside a blob that is no Secure Enclave key: enough to seal to, never opened.
private func keyFile(in directory: TemporaryDirectory, for key: P256.KeyAgreement.PrivateKey) throws {
  try CredentialKeyFile.write(
    blob: Data(repeating: 0x5A, count: 300), publicKey: key.publicKey,
    at: CredentialFiles.keyPath(in: directory.path))
}

/// The labels are the fixed, `short`-encoded strings the spec gives: a length byte, then the bytes.
@Test(.timeLimit(.minutes(1))) func theLabelsAreFixed() {
  let salt = "cerebryte/v1/gateway-credential/salt"
  let info = "cerebryte/v1/gateway-credential/key"
  #expect(SealedCredential.salt == Data([UInt8(salt.utf8.count)]) + Data(salt.utf8))
  #expect(SealedCredential.info == Data([UInt8(info.utf8.count)]) + Data(info.utf8))
  #expect(SealedCredential.tag == Data("cerebryte-gateway-credential-v1\n".utf8))
  #expect(CredentialKeyFile.tag == Data("cerebryte-gateway-credential-key-v1\n".utf8))
}

/// A sealed credential opens with the key it was sealed to, to the value sealed, in the spec's layout, and with no
/// other key. Each seal is fresh.
@Test(.timeLimit(.minutes(1))) func aSealedCredentialOpensOnlyWithItsKey() throws {
  let key = P256.KeyAgreement.PrivateKey()
  let sealed = try SealedCredential.seal(try credential(), to: key.publicKey)
  #expect(value(of: SealedCredential.open(sealed, with: key)) == fakeCredential)
  #expect(sealed.starts(with: SealedCredential.tag))
  #expect(sealed.count == SealedCredential.tag.count + 65 + 12 + fakeCredential.utf8.count + 16)
  #expect(sealed.range(of: Data(fakeCredential.utf8)) == nil)
  #expect(SealedCredential.open(sealed, with: P256.KeyAgreement.PrivateKey()) == nil)
  #expect(try SealedCredential.seal(try credential(), to: key.publicKey) != sealed)
  let longest = try credential(String(repeating: "a", count: ModelCredential.maximumCount))
  let sealedLongest = try SealedCredential.seal(longest, to: key.publicKey)
  #expect(sealedLongest.count == SealedCredential.sizeLimit)
  #expect(SealedCredential.open(sealedLongest, with: key) != nil)
}

/// A change to any byte of a sealed credential, the tag and the ephemeral key included, is refused, as is one cut
/// short, made longer, or of another form.
@Test(.timeLimit(.minutes(1))) func anAlteredSealedCredentialIsRefused() throws {
  let key = P256.KeyAgreement.PrivateKey()
  let sealed = try SealedCredential.seal(try credential(), to: key.publicKey)
  for index in sealed.indices {
    var altered = sealed
    altered[index] ^= 0x01
    #expect(SealedCredential.open(altered, with: key) == nil, "byte \(index)")
  }
  for count in [
    0, 1, SealedCredential.tag.count, SealedCredential.tag.count + 65 + 12 + 16, sealed.count - 1,
  ] {
    #expect(SealedCredential.open(sealed.prefix(count), with: key) == nil, "\(count) bytes")
  }
  #expect(SealedCredential.open(sealed + Data([0]), with: key) == nil)
  #expect(SealedCredential.open(Data(repeating: 0, count: SealedCredential.sizeLimit + 1), with: key) == nil)
}

/// A sealed value that is not a credential, say one with a newline in it, opens to nothing.
@Test(.timeLimit(.minutes(1))) func aSealedValueThatIsNoCredentialIsRefused() throws {
  let key = P256.KeyAgreement.PrivateKey()
  let ephemeral = P256.KeyAgreement.PrivateKey()
  let symmetric = try ephemeral.sharedSecretFromKeyAgreement(with: key.publicKey).hkdfDerivedSymmetricKey(
    using: SHA256.self, salt: SealedCredential.salt, sharedInfo: SealedCredential.info, outputByteCount: 32)
  let header = SealedCredential.tag + ephemeral.publicKey.x963Representation
  let built = { (value: Data) throws -> Data in
    let box = try AES.GCM.seal(
      value, using: symmetric, authenticating: header + key.publicKey.x963Representation)
    return header + (try #require(box.combined))
  }
  #expect(value(of: SealedCredential.open(try built(Data(fakeCredential.utf8)), with: key)) == fakeCredential)
  #expect(SealedCredential.open(try built(Data("test credential\n".utf8)), with: key) == nil)
}

/// The key file gives its public key back when its tag, length and digest are right, and refuses it otherwise,
/// whatever byte changed, without the blob ever reaching the Secure Enclave.
@Test(.timeLimit(.minutes(1))) func theKeyFileIsCheckedBeforeItsBlobIsUsed() throws {
  let directory = try TemporaryDirectory()
  let key = P256.KeyAgreement.PrivateKey()
  let path = CredentialFiles.keyPath(in: directory.path)
  #expect(throws: CredentialFileError.noKey) { try CredentialKeyFile.publicKey(at: path) }
  try keyFile(in: directory, for: key)
  #expect(try directory.mode(of: path) == 0o600)
  #expect(try CredentialKeyFile.publicKey(at: path).x963Representation == key.publicKey.x963Representation)
  // Written whole, and never in place of a key: the sealed credential would be lost with it.
  #expect(throws: CredentialFileError.self) {
    try keyFile(in: directory, for: P256.KeyAgreement.PrivateKey())
  }
  let contents = try Data(contentsOf: URL(fileURLWithPath: path))
  for index in contents.indices {
    var altered = contents
    altered[index] ^= 0x01
    let other = directory.file("altered-\(index)")
    try OwnerOnlyPath.writeNew(other, contents: altered)
    #expect(throws: CredentialFileError.self, "byte \(index)") { try CredentialKeyFile.publicKey(at: other) }
  }
}

/// The key file and the sealed credential are owner-only files, never reached through a symbolic link.
@Test(.timeLimit(.minutes(1))) func theCredentialsFilesAreOwnerOnly() throws {
  let directory = try TemporaryDirectory()
  let key = P256.KeyAgreement.PrivateKey()
  try keyFile(in: directory, for: key)
  let path = CredentialFiles.keyPath(in: directory.path)
  #expect(chmod(path, 0o644) == 0)
  #expect(throws: CredentialFileError.storage(.insecurePermissions(path: path))) {
    try CredentialFiles.write(try credential(), in: directory.path)
  }
  #expect(chmod(path, 0o600) == 0)
  try CredentialFiles.write(try credential(), in: directory.path)
  let sealedPath = CredentialFiles.sealedPath(in: directory.path)
  #expect(try directory.mode(of: sealedPath) == 0o600)
  #expect(chmod(sealedPath, 0o640) == 0)
  #expect(throws: CredentialReadError.self) {
    try SealedCredentialSource(stateDirectory: directory.path).read()
  }
  let linked = try TemporaryDirectory()
  #expect(symlink(path, CredentialFiles.keyPath(in: linked.path)) == 0)
  #expect(throws: CredentialFileError.self) { try CredentialFiles.write(try credential(), in: linked.path) }
}

/// Setting a credential puts a new file in place of the old one, never writing into it, and needs the gateway's
/// key: without one it says to start the gateway first.
@Test(.timeLimit(.minutes(1))) func settingACredentialReplacesTheFileWhole() throws {
  let directory = try TemporaryDirectory()
  #expect(throws: CredentialFileError.noKey) {
    try CredentialFiles.write(try credential(), in: directory.path)
  }
  #expect("\(CredentialFileError.noKey)".contains("cerebryte-gateway run"))
  let key = P256.KeyAgreement.PrivateKey()
  try keyFile(in: directory, for: key)
  let path = CredentialFiles.sealedPath(in: directory.path)
  try CredentialFiles.write(try credential(), in: directory.path)
  let first = try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int
  try CredentialFiles.write(try credential("test-credential-not-real-either"), in: directory.path)
  let second = try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int
  #expect(first != nil && first != second)
  let sealed = try Data(contentsOf: URL(fileURLWithPath: path))
  #expect(value(of: SealedCredential.open(sealed, with: key)) == "test-credential-not-real-either")
  #expect(try contents(ofDirectory: directory.path).keys.sorted() == ["credential-key", "credential.sealed"])
}

/// Removing the credential removes both files, and is no error when they are gone; a link is never followed.
@Test(.timeLimit(.minutes(1))) func removingTheCredentialRemovesBothFiles() throws {
  let directory = try TemporaryDirectory()
  try keyFile(in: directory, for: P256.KeyAgreement.PrivateKey())
  try CredentialFiles.write(try credential(), in: directory.path)
  try CredentialFiles.remove(in: directory.path)
  #expect(try contents(ofDirectory: directory.path).isEmpty)
  try CredentialFiles.remove(in: directory.path)
  let elsewhere = try TemporaryDirectory()
  try keyFile(in: elsewhere, for: P256.KeyAgreement.PrivateKey())
  #expect(
    symlink(CredentialFiles.keyPath(in: elsewhere.path), CredentialFiles.keyPath(in: directory.path)) == 0)
  #expect(throws: CredentialFileError.self) { try CredentialFiles.remove(in: directory.path) }
  #expect(FileManager.default.fileExists(atPath: CredentialFiles.keyPath(in: elsewhere.path)))
}

/// With a key and no sealed credential, the source reads `missing`; a sealed credential beside a damaged key, or
/// none, is `unreadable`, and neither reaches the Secure Enclave.
@Test(.timeLimit(.minutes(1))) func theSourceTellsMissingFromUnreadable() throws {
  let directory = try TemporaryDirectory()
  let source = SealedCredentialSource(stateDirectory: directory.path)
  try keyFile(in: directory, for: P256.KeyAgreement.PrivateKey())
  #expect(throws: CredentialReadError.missing) { try source.read() }
  try CredentialFiles.write(try credential(), in: directory.path)
  let keyPath = CredentialFiles.keyPath(in: directory.path)
  var damaged = try Data(contentsOf: URL(fileURLWithPath: keyPath))
  damaged[damaged.count - 1] ^= 0x01
  try OwnerOnlyPath.replace(keyPath, contents: damaged)
  #expect(throws: CredentialReadError.self) { try source.read() }
  #expect(unlink(keyPath) == 0)
  #expect(throws: CredentialReadError.self) { try source.read() }
  #expect((try? source.read()) == nil)
  try OwnerOnlyPath.replace(CredentialFiles.sealedPath(in: directory.path), contents: Data("not sealed".utf8))
  #expect(throws: CredentialReadError.self) { try source.read() }
}

/// On this Mac's Secure Enclave: the first read makes the key and reads `missing`; a credential set then reads
/// back, a sealed file altered or sealed to another key is `unreadable`, and a key file replaced by another's is
/// refused.
@Test(.tags(.hardware), .enabled(if: hardwareTestsEnabled), .timeLimit(.minutes(1)))
func theSecureEnclaveKeyOpensWhatIsSealedToIt() throws {
  let directory = try TemporaryDirectory()
  let source = SealedCredentialSource(stateDirectory: directory.path)
  #expect(throws: CredentialReadError.missing) { try source.read() }
  #expect(try directory.mode(of: CredentialFiles.keyPath(in: directory.path)) == 0o600)
  #expect(throws: CredentialReadError.missing) { try source.read() }
  try CredentialFiles.write(try credential(), in: directory.path)
  #expect(value(of: try source.read()) == fakeCredential)
  let sealedPath = CredentialFiles.sealedPath(in: directory.path)
  var sealed = try Data(contentsOf: URL(fileURLWithPath: sealedPath))
  sealed[sealed.count - 1] ^= 0x01
  try OwnerOnlyPath.replace(sealedPath, contents: sealed)
  #expect(throws: CredentialReadError.self) { try source.read() }
  try OwnerOnlyPath.replace(
    sealedPath,
    contents: try SealedCredential.seal(try credential(), to: P256.KeyAgreement.PrivateKey().publicKey))
  #expect(throws: CredentialReadError.self) { try source.read() }

  let other = try TemporaryDirectory()
  #expect(throws: CredentialReadError.missing) {
    try SealedCredentialSource(stateDirectory: other.path).read()
  }
  let mine = try CredentialKeyFile.load(at: CredentialFiles.keyPath(in: directory.path))
  let theirs = try CredentialKeyFile.load(at: CredentialFiles.keyPath(in: other.path))
  let mixed = other.file("mixed")
  try CredentialKeyFile.write(blob: theirs.dataRepresentation, publicKey: mine.publicKey, at: mixed)
  #expect(throws: CredentialFileError.self) { try CredentialKeyFile.load(at: mixed) }
}
