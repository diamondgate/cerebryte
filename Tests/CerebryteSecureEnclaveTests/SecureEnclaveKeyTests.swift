import CerebryteProtocol
import CerebryteSecureEnclave
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

extension Tag {
  /// Needs this Mac's Secure Enclave. Opt in with `CEREBRYTE_HARDWARE_TESTS=1`; never run in CI.
  @Tag static var hardware: Self
}

/// Hardware tests run only when asked for, on a Mac with a Secure Enclave: a virtual machine has none. They create
/// keys without any access-control condition, so no prompt ever appears, and keep them only as blobs in a
/// temporary directory: nothing reaches the keychain, and nothing is left once the directory is removed.
private let hardwareTestsEnabled =
  ProcessInfo.processInfo.environment["CEREBRYTE_HARDWARE_TESTS"] == "1"
  && SecureEnclaveCompositeSigningKey.isAvailable

private let message = Data("cerebryte.test.message".utf8)
private let context = Data("cerebryte.test.context".utf8)

@Test(.timeLimit(.minutes(1)), .diagRecorded, .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func aHardwareKeyIsCreatedReloadedAndSignsUnderTheCompositeVerifier() throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("node-key")
  let created = try SecureEnclaveKeyFile.create(at: path)
  #expect(try directory.mode(of: path) == 0o600)

  let reloaded = try SecureEnclaveKeyFile.load(at: path)
  #expect(reloaded.publicKey.rawRepresentation == created.publicKey.rawRepresentation)
  let signature = try reloaded.signature(for: message, context: context)
  try created.publicKey.verify(signature, for: message, context: context)
  let published = try CompositePublicKey(rawRepresentation: created.publicKey.rawRepresentation)
  try published.verify(signature, for: message, context: context)
  #expect(throws: CompositeSignatureError.invalidSignature) {
    try published.verify(signature, for: message, context: Data("cerebryte.test.other".utf8))
  }
}

/// A signed object signed by the hardware key passes the signed-object verifier, which sees only the composite key.
@Test(.timeLimit(.minutes(1)), .diagRecorded, .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func aSignedObjectSignedByAHardwareKeyVerifies() throws {
  let key = try SecureEnclaveCompositeSigningKey()
  let fleetID = UUID()
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .heartbeat, fleetID: fleetID,
    uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: 1_000, expiresAt: 1_060, epoch: 1, rosterVersion: 1,
    signer: .rosterKey("mac-1"), audience: "coordinator")
  let object = try SignedObject.sign(
    header: header, body: Data("{}".utf8), signers: [.identity(.rosterKey("mac-1"), key)])
  let verifier = SignedObjectVerifier(
    policy: VerifierPolicy(
      fleetID: fleetID, audiences: ["coordinator"], minimumSuite: .compositeMLDSA65ECDSAP256),
    clock: ManualClock(1_010), replayStore: InMemoryReplayStore())
  let verified = try verifier.verify(
    object.encoded, expecting: .heartbeat, signers: OneSigner(id: "mac-1", key: key.publicKey),
    highestEpochSeen: 1)
  #expect(verified.object.contentHash == object.contentHash)
}

private struct OneSigner: SignerDirectory {
  let id: String
  let key: CompositePublicKey

  var rosterVersion: UInt64 { 1 }
  var rosterContentHash: Data { Data(repeating: 0, count: 32) }
  var acceptedUnderDevelopmentKey: Bool { false }

  func entry(for reference: SignerReference) -> DirectoryEntry? {
    reference == .rosterKey(id)
      ? DirectoryEntry(identityKey: key, presenceKey: nil, isActive: true, expiresAt: nil) : nil
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func eachHardwareKeyIsNew() throws {
  let first = try SecureEnclaveCompositeSigningKey()
  let second = try SecureEnclaveCompositeSigningKey()
  #expect(first.publicKey.rawRepresentation != second.publicKey.rawRepresentation)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func aHardwareKeyFileIsNeverReplaced() throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("node-key")
  let created = try SecureEnclaveKeyFile.create(at: path)
  #expect(throws: SecureEnclaveKeyFileError.alreadyExists) { try SecureEnclaveKeyFile.create(at: path) }
  #expect(
    try SecureEnclaveKeyFile.load(at: path).publicKey.rawRepresentation == created.publicKey.rawRepresentation
  )
}

/// Any byte changed after the tag is caught by the file's own digest, before the Secure Enclave is given the
/// blobs: CryptoKit stops the process on some malformed blobs rather than throwing.
@Test(.timeLimit(.minutes(1)), .diagRecorded, .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func aDamagedHardwareKeyFileIsRefusedBeforeItsBlobsAreLoaded() throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("node-key")
  _ = try SecureEnclaveKeyFile.create(at: path)
  let contents = try Data(contentsOf: URL(fileURLWithPath: path))
  for offset in [
    SecureEnclaveKeyFile.tag.count, SecureEnclaveKeyFile.tag.count + 10, contents.count / 2,
    contents.count - 1,
  ] {
    var damaged = contents
    damaged[offset] ^= 0x01
    let copy = directory.file("damaged-\(offset)")
    try writeOwnerOnly(damaged, to: copy)
    #expect(throws: SecureEnclaveKeyFileError.malformed) { try SecureEnclaveKeyFile.load(at: copy) }
  }
}

/// Blobs that give back another key than the one recorded beside them are refused, digest or not.
@Test(.timeLimit(.minutes(1)), .diagRecorded, .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func blobsOfAnotherKeyThanTheRecordedOneAreRefused() throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("node-key")
  _ = try SecureEnclaveKeyFile.create(at: path)
  let other = try SecureEnclaveCompositeSigningKey()
  let contents = try Data(contentsOf: URL(fileURLWithPath: path))
  let blobs = contents.prefix(contents.count - 32 - 2017)
  let relabelled = blobs + other.publicKey.rawRepresentation
  let copy = directory.file("relabelled")
  try writeOwnerOnly(relabelled + Data(SHA256.hash(data: relabelled)), to: copy)
  #expect(throws: SecureEnclaveKeyFileError.malformed) { try SecureEnclaveKeyFile.load(at: copy) }
}

// MARK: - Without the Secure Enclave

/// A file with another type tag, such as a software node key, is refused before any of it is read as a blob.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFileWithAnotherTypeTagIsRefusedBeforeItIsLoaded() throws {
  let directory = try TemporaryDirectory()
  let software = directory.file("software-key")
  _ = try NodeKeyFile.create(at: software)
  #expect(throws: SecureEnclaveKeyFileError.malformed) { try SecureEnclaveKeyFile.load(at: software) }

  var tag = SecureEnclaveKeyFile.tag
  tag[tag.startIndex] ^= 0x01
  let mistagged = directory.file("mistagged")
  try writeOwnerOnly(tag + Data(repeating: 0, count: 4096), to: mistagged)
  #expect(throws: SecureEnclaveKeyFileError.malformed) { try SecureEnclaveKeyFile.load(at: mistagged) }
}

/// The right tag with a digest that does not match never reaches the Secure Enclave.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFileWhoseDigestDoesNotMatchIsRefused() throws {
  let directory = try TemporaryDirectory()
  var contents = SecureEnclaveKeyFile.tag
  for blob in [Data(repeating: 1, count: 40), Data(repeating: 2, count: 30)] {
    contents.append(contentsOf: [
      UInt8(blob.count >> 24), UInt8((blob.count >> 16) & 0xff), UInt8((blob.count >> 8) & 0xff),
      UInt8(blob.count & 0xff),
    ])
    contents.append(blob)
  }
  contents.append(Data(repeating: 3, count: 2017 + 32))
  let path = directory.file("forged")
  try writeOwnerOnly(contents, to: path)
  #expect(throws: SecureEnclaveKeyFileError.malformed) { try SecureEnclaveKeyFile.load(at: path) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func truncatedAndEmptyFilesAreRefused() throws {
  let directory = try TemporaryDirectory()
  for (name, contents) in [
    ("empty", Data()), ("tag-only", SecureEnclaveKeyFile.tag),
    ("short", SecureEnclaveKeyFile.tag + Data([0, 0])),
  ] {
    let path = directory.file(name)
    try writeOwnerOnly(contents, to: path)
    #expect(throws: SecureEnclaveKeyFileError.malformed) { try SecureEnclaveKeyFile.load(at: path) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aKeyFileOpenToOthersOrMissingIsRefused() throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("node-key")
  try writeOwnerOnly(SecureEnclaveKeyFile.tag, to: path)
  #expect(chmod(path, 0o640) == 0)
  #expect(throws: SecureEnclaveKeyFileError.storage(.insecurePermissions(path: path))) {
    try SecureEnclaveKeyFile.load(at: path)
  }
  let missing = directory.file("missing")
  #expect(throws: SecureEnclaveKeyFileError.storage(.io(path: missing, errno: ENOENT))) {
    try SecureEnclaveKeyFile.load(at: missing)
  }
}

private func writeOwnerOnly(_ contents: Data, to path: String) throws {
  guard
    FileManager.default.createFile(atPath: path, contents: contents, attributes: [.posixPermissions: 0o600])
  else { throw POSIXError(.EIO) }
}
