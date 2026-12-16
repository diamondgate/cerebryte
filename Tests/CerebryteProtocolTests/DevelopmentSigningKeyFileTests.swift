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

@Test(.timeLimit(.minutes(1))) func keyIsCreatedOnFirstRunAndReloadedAfterwards() throws {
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

@Test(.timeLimit(.minutes(1)), arguments: [0o644, 0o640, 0o604, 0o620, 0o602, 0o700, 0o601] as [mode_t])
func keyFileReadableOrWritableByOthersIsRefused(permissions: mode_t) throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("key").path
    _ = try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    #expect(chmod(path, permissions) == 0)
    if permissions & 0o077 == 0 {
      _ = try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    } else {
      #expect(throws: DevelopmentSigningKeyFileError.insecurePermissions) {
        try DevelopmentSigningKeyFile.loadOrCreate(at: path)
      }
    }
  }
}

@Test(.timeLimit(.minutes(1))) func symlinkedKeyFileIsRefused() throws {
  try withTemporaryDirectory { directory in
    let target = directory.appendingPathComponent("real").path
    let link = directory.appendingPathComponent("link").path
    _ = try DevelopmentSigningKeyFile.loadOrCreate(at: target)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    #expect(throws: DevelopmentSigningKeyFileError.notARegularFile) {
      try DevelopmentSigningKeyFile.loadOrCreate(at: link)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func directoryAtTheKeyPathIsRefused() throws {
  try withTemporaryDirectory { directory in
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("key"), withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    #expect(throws: DevelopmentSigningKeyFileError.notARegularFile) {
      try DevelopmentSigningKeyFile.loadOrCreate(at: directory.appendingPathComponent("key").path)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func malformedKeyFilesAreRefused() throws {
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
      #expect(throws: DevelopmentSigningKeyFileError.malformed) {
        try DevelopmentSigningKeyFile.loadOrCreate(at: path)
      }
    }
  }
}

@Test(.timeLimit(.minutes(1))) func missingParentDirectoryIsAnIOError() throws {
  try withTemporaryDirectory { directory in
    let path = directory.appendingPathComponent("absent/key").path
    #expect(throws: DevelopmentSigningKeyFileError.io(errno: ENOENT)) {
      try DevelopmentSigningKeyFile.loadOrCreate(at: path)
    }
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
