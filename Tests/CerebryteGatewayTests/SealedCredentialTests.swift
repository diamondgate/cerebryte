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
/// other key. Each seal is fresh, and every one has the same size, whatever the value's length.
@Test(.timeLimit(.minutes(1))) func aSealedCredentialOpensOnlyWithItsKey() throws {
  let key = P256.KeyAgreement.PrivateKey()
  let sealed = try SealedCredential.seal(try credential(), to: key.publicKey)
  #expect(value(of: SealedCredential.open(sealed, with: key)) == fakeCredential)
  #expect(sealed.starts(with: SealedCredential.tag))
  #expect(sealed.count == SealedCredential.tag.count + 65 + 12 + 2 + 4096 + 16)
  #expect(sealed.range(of: Data(fakeCredential.utf8)) == nil)
  #expect(SealedCredential.open(sealed, with: P256.KeyAgreement.PrivateKey()) == nil)
  #expect(try SealedCredential.seal(try credential(), to: key.publicKey) != sealed)
  let longest = try credential(String(repeating: "a", count: ModelCredential.maximumCount))
  let sealedLongest = try SealedCredential.seal(longest, to: key.publicKey)
  #expect(sealedLongest.count == sealed.count)
  #expect(value(of: SealedCredential.open(sealedLongest, with: key)) == String(repeating: "a", count: 4096))
  let shortest = try SealedCredential.seal(try credential("a"), to: key.publicKey)
  #expect(shortest.count == sealed.count)
  #expect(value(of: SealedCredential.open(shortest, with: key)) == "a")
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
  #expect(SealedCredential.open(Data(repeating: 0, count: SealedCredential.size + 1), with: key) == nil)
}

/// A sealed value that is not a credential, say one with a newline in it, opens to nothing, as does one whose length
/// is more than a credential's or the padding after it is not zeros, or one not padded to the one size.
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
  let padded = { (value: Data, count: Int) -> Data in
    var plaintext = Data([UInt8(count >> 8), UInt8(count & 0xFF)]) + value
    plaintext.append(Data(repeating: 0, count: 4098 - plaintext.count))
    return plaintext
  }
  let fake = Data(fakeCredential.utf8)
  #expect(value(of: SealedCredential.open(try built(padded(fake, fake.count)), with: key)) == fakeCredential)
  #expect(SealedCredential.open(try built(padded(Data("test credential\n".utf8), 16)), with: key) == nil)
  #expect(SealedCredential.open(try built(padded(fake, 0)), with: key) == nil)
  #expect(SealedCredential.open(try built(padded(fake, 4097)), with: key) == nil)
  #expect(SealedCredential.open(try built(padded(fake, fake.count - 1)), with: key) == nil)
  var nonzero = padded(fake, fake.count)
  nonzero[4097] = 1
  #expect(SealedCredential.open(try built(nonzero), with: key) == nil)
  #expect(SealedCredential.open(try built(fake), with: key) == nil)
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

/// A directory above the state directory that others may write to, its group or everyone, is refused wherever the
/// credential's files are reached: as they are set, removed and read, each read, the one after a 401 included,
/// checking again. One that is sticky, as `/tmp` is, or that only its owner writes, is not.
@Test(.timeLimit(.minutes(1))) func aDirectoryAboveOthersMayWriteIsRefused() throws {
  let base = try TemporaryDirectory()
  let shared = base.file("shared")
  let state = "\(shared)/state"
  #expect(mkdir(shared, 0o700) == 0)
  #expect(mkdir(state, 0o700) == 0)
  try CredentialKeyFile.write(
    blob: Data(repeating: 0x5A, count: 300), publicKey: P256.KeyAgreement.PrivateKey().publicKey,
    at: CredentialFiles.keyPath(in: state))
  let source = SealedCredentialSource(stateDirectory: state)
  #expect(throws: CredentialReadError.missing) { try source.read() }
  let refused = StorageError.insecurePermissions(path: shared)
  for mode: mode_t in [0o770, 0o720, 0o757, 0o702, 0o777] {
    #expect(chmod(shared, mode) == 0)
    #expect(throws: CredentialFileError.storage(refused), "\(String(mode, radix: 8))") {
      try CredentialFiles.write(try credential(), in: state)
    }
    #expect(throws: CredentialFileError.storage(refused), "\(String(mode, radix: 8))") {
      try CredentialFiles.remove(in: state)
    }
    #expect(throws: CredentialReadError.unreadable(detail: "state directory: \(refused)")) {
      try source.read()
    }
  }
  #expect(FileManager.default.fileExists(atPath: CredentialFiles.keyPath(in: state)))
  for mode: mode_t in [0o1777, 0o1770, 0o755, 0o700] {
    #expect(chmod(shared, mode) == 0)
    #expect(throws: CredentialReadError.missing, "\(String(mode, radix: 8))") { try source.read() }
    try CredentialFiles.write(try credential(), in: state)
    #expect(unlink(CredentialFiles.sealedPath(in: state)) == 0)
  }
}

/// A state directory named from the working directory has the directories above the working directory checked
/// too. Alone in a process of its own, as it changes the working directory.
@Test(.timeLimit(.minutes(1)), .enabled(if: Alone.isPossible))
func aStateDirectoryFromTheWorkingOneHasTheDirectoriesAboveItChecked() throws {
  guard Alone.isAlone else {
    try Alone.run("aStateDirectoryFromTheWorkingOneHasTheDirectoriesAboveItChecked")
    return
  }
  let base = try TemporaryDirectory()
  let shared = base.file("shared")
  #expect(mkdir(shared, 0o775) == 0)
  #expect(chmod(shared, 0o775) == 0)
  #expect(mkdir("\(shared)/working", 0o700) == 0)
  #expect(mkdir("\(shared)/working/state", 0o700) == 0)
  #expect(chdir("\(shared)/working") == 0)
  #expect(throws: CredentialFileError.storage(.insecurePermissions(path: shared))) {
    try CredentialFiles.remove(in: "state")
  }
  #expect(chmod(shared, 0o700) == 0)
  try CredentialFiles.remove(in: "state")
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
  // A file a start refused for its mode is removed all the same.
  let loose = try TemporaryDirectory()
  try keyFile(in: loose, for: P256.KeyAgreement.PrivateKey())
  try CredentialFiles.write(try credential(), in: loose.path)
  #expect(chmod(CredentialFiles.keyPath(in: loose.path), 0o644) == 0)
  #expect(chmod(CredentialFiles.sealedPath(in: loose.path), 0o666) == 0)
  try CredentialFiles.remove(in: loose.path)
  #expect(try contents(ofDirectory: loose.path).isEmpty)
  #expect(mkdir(CredentialFiles.keyPath(in: loose.path), 0o700) == 0)
  #expect(throws: CredentialFileError.self) { try CredentialFiles.remove(in: loose.path) }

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

/// A file of another user is not removed: here each of the test's own files, removed as though for a user who is
/// not the test's, while the other is gone or the same.
@Test(.timeLimit(.minutes(1))) func aFileOfAnotherUserIsNotRemoved() throws {
  let other = geteuid() == 0 ? 1 : 0
  let directory = try TemporaryDirectory()
  try keyFile(in: directory, for: P256.KeyAgreement.PrivateKey())
  #expect(throws: CredentialFileError.storage(.wrongOwner(path: CredentialFiles.keyPath(in: directory.path))))
  {
    try CredentialFiles.remove(in: directory.path, owner: uid_t(other))
  }
  #expect(FileManager.default.fileExists(atPath: CredentialFiles.keyPath(in: directory.path)))
  try CredentialFiles.write(try credential(), in: directory.path)
  let sealed = CredentialFiles.sealedPath(in: directory.path)
  #expect(throws: CredentialFileError.storage(.wrongOwner(path: sealed))) {
    try CredentialFiles.remove(in: directory.path, owner: uid_t(other))
  }
  #expect(FileManager.default.fileExists(atPath: sealed))
  try CredentialFiles.remove(in: directory.path, owner: geteuid())
  #expect(try contents(ofDirectory: directory.path).isEmpty)
}

/// A sealed credential whose key is gone says what to do: remove it, start once, and set it again.
@Test(.timeLimit(.minutes(1))) func aSealedCredentialWithoutItsKeySaysHowToRecover() throws {
  let directory = try TemporaryDirectory()
  try keyFile(in: directory, for: P256.KeyAgreement.PrivateKey())
  try CredentialFiles.write(try credential(), in: directory.path)
  #expect(unlink(CredentialFiles.keyPath(in: directory.path)) == 0)
  #expect(throws: CredentialFileError.sealedWithoutKey) {
    try CredentialFiles.write(try credential(), in: directory.path)
  }
  #expect(throws: CredentialReadError.unreadable(detail: "\(CredentialFileError.sealedWithoutKey)")) {
    try SealedCredentialSource(stateDirectory: directory.path).read()
  }
  let said = "\(CredentialFileError.sealedWithoutKey)"
  for step in ["credential remove", "cerebryte-gateway run", "credential set"] {
    #expect(said.contains(step))
  }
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
@Test(.timeLimit(.minutes(1)), .tags(.hardware), .enabled(if: hardwareTestsEnabled))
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

/// A directory above the state directory that another user owns, which that user could move or replace, is
/// refused, whatever its mode; one root or the gateway's user owns is not.
@Test(.timeLimit(.minutes(1))) func aDirectoryAboveAnotherUserOwnsIsRefused() throws {
  let base = try TemporaryDirectory()
  let state = base.file("state")
  #expect(mkdir(state, 0o700) == 0)
  try CredentialFiles.checkDirectory(state)
  // Seen as a gateway run by another user, the temporary directory's own user-owned ancestors are another's.
  var first: String?
  var info = stat()
  var path = ""
  for component in base.path.split(separator: "/") {
    path += "/\(component)"
    if lstat(path, &info) == 0, info.st_uid != 0 {
      first = path
      break
    }
  }
  let owned = try #require(first)
  #expect(throws: StorageError.wrongOwner(path: owned)) {
    try CredentialFiles.checkDirectory(state, owner: geteuid() &+ 4242)
  }
}
