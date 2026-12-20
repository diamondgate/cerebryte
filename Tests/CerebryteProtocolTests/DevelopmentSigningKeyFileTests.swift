import CerebryteProtocol
import Foundation
import Testing

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

@Test(.timeLimit(.minutes(1)), .diagRecorded) func keyIsCreatedOnFirstRunAndReloadedAfterwards() throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("development-signing-key").path
    let created = try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    let reloaded = try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    #expect(reloaded.publicKey.rawRepresentation == created.publicKey.rawRepresentation)
    let message = Data("roster".utf8)
    let context = Data("cerebryte/v1/roster".utf8)
    try created.publicKey.verify(
      try reloaded.signature(for: message, context: context), for: message, context: context)
    #expect(try mode(of: path) == 0o600)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["development-signing-key"])
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [0o644, 0o640, 0o604, 0o620, 0o602, 0o700, 0o601] as [mode_t])
func keyFileReadableOrWritableByOthersIsRefused(permissions: mode_t) throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("key").path
    _ = try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    #expect(chmod(path, permissions) == 0)
    if permissions & 0o077 == 0 {
      _ = try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    } else {
      #expect(throws: SigningKeyFileError.insecurePermissions) {
        try DevelopmentSigningKeyFile.loadOrCreate(at: path)
      }
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func symlinkedKeyFileIsRefused() throws {
  try withTemporaryDirectory { directory in
    let target = directory.appendingPathComponent("real").path
    let link = directory.appendingPathComponent("link").path
    _ = try DevelopmentSigningKeyFile.loadOrCreate(at: target)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    #expect(throws: SigningKeyFileError.notARegularFile) {
      try DevelopmentSigningKeyFile.loadOrCreate(at: link)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func directoryAtTheKeyPathIsRefused() throws {
  try withTemporaryDirectory { directory in
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("key"), withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    #expect(throws: SigningKeyFileError.notARegularFile) {
      try DevelopmentSigningKeyFile.loadOrCreate(at: directory.appendingPathComponent("key").path)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func malformedKeyFilesAreRefused() throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("key").path
    _ = try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    let valid = try Data(contentsOf: URL(fileURLWithPath: path))
    let corrupted: [Data] = [
      Data(),
      valid.dropLast(),
      valid + [0x00],
      flipping(valid, at: 0),
      // Inside the ML-DSA public-key hash: the integrity check must catch it.
      flipping(valid, at: valid.count - 32 - 1),
    ]
    for bytes in corrupted {
      try write(bytes, to: path)
      #expect(throws: SigningKeyFileError.malformed) {
        try DevelopmentSigningKeyFile.loadOrCreate(at: path)
      }
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func missingParentDirectoryIsAnIOError() throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("absent/key").path
    #expect(throws: SigningKeyFileError.io(errno: ENOENT)) {
      try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    }
  }
}

// MARK: - Node key file

/// A node's key is created once, at init, and only loaded afterwards: creating it again never replaces it, and
/// loading never creates one.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeKeyIsCreatedOnceAndLoadedAfterwards() throws {
  try withTemporaryDirectory { directory in
    let path = NodeKeyFile.path(in: directory.path)
    #expect(path == directory.appendingPathComponent("node-key").path)
    #expect(throws: SigningKeyFileError.io(errno: ENOENT)) { try NodeKeyFile.load(at: path) }
    let created = try NodeKeyFile.create(at: path)
    #expect(try NodeKeyFile.load(at: path).publicKey.rawRepresentation == created.publicKey.rawRepresentation)
    #expect(try mode(of: path) == 0o600)
    #expect(throws: SigningKeyFileError.alreadyExists) { try NodeKeyFile.create(at: path) }
    #expect(try NodeKeyFile.load(at: path).publicKey.rawRepresentation == created.publicKey.rawRepresentation)
    #expect(chmod(path, 0o640) == 0)
    #expect(throws: SigningKeyFileError.insecurePermissions) { try NodeKeyFile.load(at: path) }
  }
}

/// Each key file carries its own type tag, so the development key is never loaded as a node's key, nor a
/// node's key as the development key.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aKeyFileOfTheOtherKindIsRefused() throws {
  try withTemporaryDirectory { directory in
    let development = directory.appendingPathComponent("development").path
    let node = directory.appendingPathComponent("node").path
    _ = try DevelopmentSigningKeyFile.loadOrCreate(at: development)
    _ = try NodeKeyFile.create(at: node)
    #expect(throws: SigningKeyFileError.malformed) { try NodeKeyFile.load(at: development) }
    #expect(throws: SigningKeyFileError.malformed) { try DevelopmentSigningKeyFile.loadOrCreate(at: node) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSymlinkedNodeKeyFileIsRefused() throws {
  try withTemporaryDirectory { directory in
    let target = directory.appendingPathComponent("real").path
    let link = directory.appendingPathComponent("link").path
    _ = try NodeKeyFile.create(at: target)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    #expect(throws: SigningKeyFileError.notARegularFile) { try NodeKeyFile.load(at: link) }
    #expect(throws: SigningKeyFileError.alreadyExists) { try NodeKeyFile.create(at: link) }
  }
}

// MARK: - Tagged key file

/// The file keeps any fixed-length secret behind its tag, not only signing keys.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTaggedKeyFileKeepsAnyFixedLengthSecret() throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("secret").path
    let file = TaggedKeyFile<FixedSecret>(tag: Data("cerebryte-test-secret-v1\n".utf8))
    let created = try file.create(at: path)
    #expect(try file.load(at: path) == created)
    #expect(try mode(of: path) == 0o600)
    #expect(throws: SigningKeyFileError.alreadyExists) { try file.create(at: path) }
    let valid = try Data(contentsOf: URL(fileURLWithPath: path))
    for bytes in [valid.dropLast(), valid + [0x00], flipping(valid, at: 0)] {
      try write(bytes, to: path)
      #expect(throws: SigningKeyFileError.malformed) { try file.load(at: path) }
    }
  }
}

/// A prekey's private half is kept as its integrity-checked representation, the seed and the SHA3-256 of its public
/// key, so a damaged file is refused rather than read as another key.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPrekeyIsKeptWithItsIntegrityCheck() throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("prekey").path
    let tag = Data("cerebryte-test-prekey-v1\n".utf8)
    let file = TaggedKeyFile<PrekeyPrivateKey>(tag: tag)
    let created = try file.create(at: path)
    #expect(try file.load(at: path).publicKeyRepresentation == created.publicKeyRepresentation)
    #expect(PrekeyPrivateKey.representationCount == 64)
    let valid = try Data(contentsOf: URL(fileURLWithPath: path))
    #expect(valid.count == tag.count + 64)
    // The first and last bytes of the seed, then of the public key's hash.
    for offset in [tag.count, tag.count + 31, tag.count + 32, valid.count - 1] {
      try write(flipping(valid, at: offset), to: path)
      #expect(throws: SigningKeyFileError.malformed, "byte \(offset - tag.count)") { try file.load(at: path) }
    }
  }
}

/// Exactly 32 bytes, with no integrity check of its own.
private struct FixedSecret: TaggedSecret, Equatable {
  static let representationCount = 32
  let representation: Data

  init(representation: Data) throws(SigningKeyFileError) {
    guard representation.count == Self.representationCount else { throw .malformed }
    self.representation = representation
  }

  static func generate() throws -> FixedSecret {
    var generator = SystemRandomNumberGenerator()
    return try FixedSecret(representation: Data((0..<representationCount).map { _ in generator.next() }))
  }
}

// MARK: - Helpers

private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
    "cerebryte-tests-\(UUID().uuidString)")
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: directory) }
  try body(directory)
}

private func mode(of path: String) throws -> mode_t {
  var info = stat()
  #expect(stat(path, &info) == 0)
  return info.st_mode & 0o777
}

/// Rewrites the file in place, keeping its 0600 mode so only the content is under test.
private func write(_ bytes: Data, to path: String) throws {
  let handle = try #require(FileHandle(forWritingAtPath: path))
  try handle.truncate(atOffset: 0)
  try handle.write(contentsOf: bytes)
  try handle.close()
}
